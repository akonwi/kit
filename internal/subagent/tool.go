package subagent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/akonwi/kit/droids"
)

var internalIdentityPattern = regexp.MustCompile(`\b(?:subagent|task|turn|message|mailbox|subreceipt)_[[:alnum:]]+\b`)

// RedactInternalIdentities removes runtime and persistence identities from text
// crossing into parent model context. Native diagnostics retain the full text.
func RedactInternalIdentities(text string) string {
	return internalIdentityPattern.ReplaceAllString(text, "<internal>")
}

// ToolService constructs model-facing asynchronous delegation tools.
type ToolService struct {
	Supervisor           *Supervisor
	Requests             RequestRepository
	Owners               OwnerResolver
	Definitions          Loader
	ResolveConfiguration func(context.Context, string, string) (string, string, error)

	catalogMu              sync.RWMutex
	pluginCatalogNext      uint64
	pluginCatalogProviders map[string]pluginCatalogProvider
}

// Tool creates one owner-bound tool over an immutable definition catalog.
func (s *ToolService) Tool(ownerSessionID string, catalog Catalog) (droids.AnyTool, error) {
	if s == nil || s.Supervisor == nil || s.Owners == nil || s.ResolveConfiguration == nil {
		return nil, errors.New("subagent tool service is not initialized")
	}
	copied, err := NewCatalog(catalog.Definitions()...)
	if err != nil {
		return nil, err
	}
	return droids.NewTool(droids.Tool[toolArguments]{
		Name:        "subagent",
		Description: "Work with durable named child-agent sessions. Address subagents only by configured agent name. Ask waits for an explicit reply; send returns a reply-capable receipt immediately. Use post for routine updates and questions that can be answered later. It queues a plain message without waiting; do not poll or reply to acknowledgements. Message steers active work or queues a follow-up. Actions: list_agents, start, message, inspect, wait, cancel, dismiss, post, ask, send, inspect_request.",
		Parameters:  modelToolParameters(),
		Mode:        droids.ModeSequential,
		Execute: func(ctx context.Context, call droids.ToolContext, arguments toolArguments, _ droids.ToolUpdate) (droids.ToolResult, error) {
			catalog, err := s.effectiveCatalog(ownerSessionID, copied)
			if err != nil {
				result := droids.ToolText(err.Error())
				result.IsError = true
				return result, nil
			}
			return s.execute(ctx, ownerSessionID, catalog, call, arguments), nil
		},
	})
}

type pluginCatalogProvider struct {
	generation uint64
	read       func() (Catalog, error)
}

// RegisterPluginCatalogProvider installs one session runtime's authoritative
// applied contribution source. Cleanup cannot remove a replacement generation.
func (s *ToolService) RegisterPluginCatalogProvider(sessionID string, provider func() (Catalog, error)) (func(), error) {
	if s == nil || strings.TrimSpace(sessionID) == "" || provider == nil {
		return nil, errors.New("plugin subagent catalog provider is required")
	}
	s.catalogMu.Lock()
	if s.pluginCatalogProviders == nil {
		s.pluginCatalogProviders = make(map[string]pluginCatalogProvider)
	}
	s.pluginCatalogNext++
	generation := s.pluginCatalogNext
	s.pluginCatalogProviders[sessionID] = pluginCatalogProvider{generation: generation, read: provider}
	s.catalogMu.Unlock()
	return func() {
		s.catalogMu.Lock()
		defer s.catalogMu.Unlock()
		if current, ok := s.pluginCatalogProviders[sessionID]; ok && current.generation == generation {
			delete(s.pluginCatalogProviders, sessionID)
		}
	}, nil
}

func (s *ToolService) effectiveCatalog(sessionID string, base Catalog) (Catalog, error) {
	s.catalogMu.RLock()
	provider := s.pluginCatalogProviders[sessionID]
	s.catalogMu.RUnlock()
	definitions := base.Definitions()
	if provider.read != nil {
		pluginCatalog, err := provider.read()
		if err != nil {
			return Catalog{}, err
		}
		definitions = append(definitions, pluginCatalog.Definitions()...)
	}
	return NewCatalog(definitions...)
}

// ResolveConfiguredRecipient resolves only an owner's configured, unstarted
// sibling. The child tool receives this narrow capability, never lifecycle tools.
func (s *ToolService) ResolveConfiguredRecipient(ctx context.Context, ownerID, name string) (Definition, Owner, string, string, error) {
	if s == nil || s.Owners == nil || s.Definitions == nil || s.ResolveConfiguration == nil {
		return Definition{}, Owner{}, "", "", ErrNotFound
	}
	owner, err := s.Owners.SubagentOwner(ctx, ownerID)
	if err != nil {
		return Definition{}, Owner{}, "", "", err
	}
	if !owner.Persistent {
		return Definition{}, Owner{}, "", "", ErrTemporaryUnavailable
	}
	loaded, err := s.Definitions.Load(ctx, owner.CWD)
	if err != nil {
		return Definition{}, Owner{}, "", "", err
	}
	catalog, err := s.effectiveCatalog(ownerID, loaded.Catalog)
	if err != nil {
		return Definition{}, Owner{}, "", "", err
	}
	definition, ok := catalog.Lookup(name)
	if !ok {
		return Definition{}, Owner{}, "", "", ErrNotFound
	}
	model, thinking, _, err := resolveChildConfiguration(ctx, definition.Name, definition.Model,
		owner.Model, owner.ThinkingLevel, s.ResolveConfiguration)
	if err != nil {
		return Definition{}, Owner{}, "", "", err
	}
	return definition, owner, model, thinking, nil
}

func modelToolParameters() map[string]any {
	return map[string]any{
		"type": "object",
		"properties": map[string]any{
			"action":    map[string]any{"type": "string", "enum": []string{"list_agents", "start", "message", "inspect", "wait", "cancel", "dismiss", "post", "ask", "send", "inspect_request"}},
			"agent":     map[string]any{"type": "string", "description": "Configured agent name."},
			"message":   map[string]any{"type": "string", "description": "Initial instructions, steering message, plain post, or tracked request."},
			"inReplyTo": map[string]any{"type": "string", "description": "Optional message ID a plain post answers."},
			"receipt":   map[string]any{"type": "string", "description": "Receipt for inspect_request."},
		},
		"required":             []string{"action"},
		"additionalProperties": false,
	}
}

type toolArguments struct {
	Action    string `json:"action"`
	Agent     string `json:"agent,omitempty"`
	Message   string `json:"message,omitempty"`
	Receipt   string `json:"receipt,omitempty"`
	InReplyTo string `json:"inReplyTo,omitempty"`
}

type agentMetadata struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	Model       string `json:"model,omitempty"`
	Source      Source `json:"source"`
}

type modelConversation struct {
	AgentName         string            `json:"agent"`
	Model             string            `json:"model"`
	State             ConversationState `json:"state"`
	QueuedMessages    int               `json:"queuedMessages,omitempty"`
	LastResultSummary string            `json:"lastResultSummary,omitempty"`
}

type toolResponse struct {
	PostResult
	Action       string             `json:"action"`
	Agents       []agentMetadata    `json:"agents,omitempty"`
	Conversation *modelConversation `json:"conversation,omitempty"`
	Dismissed    bool               `json:"dismissed,omitempty"`
	Receipt      string             `json:"receipt,omitempty"`
	Reply        string             `json:"reply,omitempty"`
	RequestState RequestState       `json:"requestState,omitempty"`
	Warning      string             `json:"warning,omitempty"`
	Error        string             `json:"error,omitempty"`
}

func projectModelConversation(conversation Conversation) modelConversation {
	return modelConversation{
		AgentName: conversation.Agent.Name, Model: conversation.Model, State: conversation.State,
		QueuedMessages: conversation.QueuedTasks, LastResultSummary: conversation.LastResultSummary,
	}
}

func (s *ToolService) execute(ctx context.Context, ownerSessionID string, catalog Catalog, call droids.ToolContext, arguments toolArguments) droids.ToolResult {
	response := toolResponse{Action: arguments.Action}
	var err error
	switch arguments.Action {
	case "list_agents":
		for _, definition := range catalog.Definitions() {
			response.Agents = append(response.Agents, agentMetadata{
				Name: definition.Name, Description: definition.Description,
				Model: definition.Model, Source: definition.Source,
			})
		}
	case "start":
		var conversation Conversation
		conversation, response.Warning, err = s.startModel(ctx, ownerSessionID, catalog, arguments.Agent, arguments.Message)
		if err == nil {
			projected := projectModelConversation(conversation)
			response.Conversation = &projected
		}
	case "message":
		var conversation Conversation
		conversation, err = s.messageModel(ctx, ownerSessionID, arguments.Agent, arguments.Message)
		if err == nil {
			projected := projectModelConversation(conversation)
			response.Conversation = &projected
		}
	case "inspect":
		err = s.inspect(ctx, ownerSessionID, arguments.Agent, &response)
	case "wait":
		err = s.wait(ctx, ownerSessionID, arguments.Agent, &response)
	case "cancel":
		err = s.cancel(ctx, ownerSessionID, arguments.Agent, &response)
	case "dismiss":
		err = s.dismiss(ctx, ownerSessionID, arguments.Agent, &response)
	case "post":
		args := postArguments{Agent: arguments.Agent, Message: arguments.Message, InReplyTo: arguments.InReplyTo}
		var post Post
		post, err = newPost(ownerSessionID, call, args)
		if err == nil {
			name := strings.TrimSpace(args.Agent)
			response.PostResult, err = s.Supervisor.postToChild(ctx, ownerSessionID, "", name, args.Message, post, func() (Definition, Owner, string, string, error) {
				definition, ok := catalog.Lookup(name)
				if !ok {
					return Definition{}, Owner{}, "", "", ErrNotFound
				}
				owner, err := s.Owners.SubagentOwner(ctx, ownerSessionID)
				if err != nil {
					return Definition{}, Owner{}, "", "", err
				}
				model, thinking, _, err := resolveChildConfiguration(ctx, name, definition.Model, owner.Model, owner.ThinkingLevel, s.ResolveConfiguration)
				return definition, owner, model, thinking, err
			})
		}
	case "ask", "send":
		err = s.requestModel(ctx, ownerSessionID, catalog, call, arguments, &response)
	case "inspect_request":
		if s.Requests == nil {
			err = ErrNotFound
		} else {
			var request Request
			request, err = s.Requests.InspectSubagentRequest(ctx, ownerSessionID, "", arguments.Receipt)
			if err == nil {
				response.Receipt, response.RequestState, response.Reply = request.ID, request.State, request.Reply
				if request.DeliveryPending {
					response.Warning = "Reply is awaiting delivery through the parent mailbox."
				}
				if request.Failure != "" {
					response.Error = request.Failure
				}
			}
		}
	default:
		err = fmt.Errorf("%w: unsupported subagent action %q", ErrInvalidInput, arguments.Action)
	}
	if err != nil {
		response.Error = RedactInternalIdentities(err.Error())
	}
	raw, marshalErr := json.Marshal(response)
	if marshalErr != nil {
		return droids.ToolResult{Content: []droids.ResultContent{droids.TextContent{Text: marshalErr.Error()}}, IsError: true}
	}
	result := droids.ToolText(string(raw))
	result.IsError = err != nil
	if details, detailsErr := droids.EncodeDetails(response); detailsErr == nil {
		result.Details = details
	}
	return result
}

func (s *ToolService) start(ctx context.Context, ownerSessionID string, catalog Catalog, agentName, message string) (Conversation, Task, string, error) {
	definition, ok := catalog.Lookup(strings.TrimSpace(agentName))
	if !ok {
		return Conversation{}, Task{}, "", fmt.Errorf("agent %q: %w", agentName, ErrNotFound)
	}
	owner, err := s.Owners.SubagentOwner(ctx, ownerSessionID)
	if err != nil {
		return Conversation{}, Task{}, "", err
	}
	if !owner.Persistent {
		return Conversation{}, Task{}, "", ErrTemporaryUnavailable
	}
	if existing, existingErr := s.Supervisor.ConversationByAgent(ctx, ownerSessionID, definition.Name); existingErr == nil {
		conversation, task, err := s.Supervisor.Admit(ctx, Admission{
			OwnerSessionID: ownerSessionID, ConversationID: existing.ID, ExpectedGeneration: existing.Generation,
			Definition: existing.Agent, CWD: existing.CWD, Model: existing.Model, ThinkingLevel: existing.ThinkingLevel,
			Message: message, Now: time.Now().UTC(),
		})
		return conversation, task, "", err
	} else if !errors.Is(existingErr, ErrNotFound) {
		return Conversation{}, Task{}, "", existingErr
	}
	model, thinking, warning, err := resolveChildConfiguration(ctx, definition.Name, definition.Model, owner.Model, owner.ThinkingLevel, s.ResolveConfiguration)
	if err != nil {
		return Conversation{}, Task{}, "", err
	}
	conversation, task, err := s.Supervisor.Admit(ctx, Admission{
		OwnerSessionID: ownerSessionID, Definition: definition, CWD: owner.CWD,
		Model: model, ThinkingLevel: thinking, Message: message, Now: time.Now().UTC(),
	})
	return conversation, task, warning, err
}

func (s *ToolService) startModel(ctx context.Context, ownerSessionID string, catalog Catalog, agentName, message string) (Conversation, string, error) {
	definition, ok := catalog.Lookup(strings.TrimSpace(agentName))
	if !ok {
		return Conversation{}, "", fmt.Errorf("agent %q: %w", agentName, ErrNotFound)
	}
	if existing, err := s.Supervisor.ConversationByAgent(ctx, ownerSessionID, definition.Name); err == nil {
		conversation, sendErr := s.sendToConversation(ctx, ownerSessionID, existing, message)
		return conversation, "", sendErr
	} else if !errors.Is(err, ErrNotFound) {
		return Conversation{}, "", err
	}
	conversation, _, warning, err := s.start(ctx, ownerSessionID, catalog, definition.Name, message)
	return conversation, warning, err
}

func (s *ToolService) messageModel(ctx context.Context, ownerSessionID, agentName, message string) (Conversation, error) {
	conversation, err := s.resolveModelConversation(ctx, ownerSessionID, agentName)
	if err != nil {
		return Conversation{}, err
	}
	return s.sendToConversation(ctx, ownerSessionID, conversation, message)
}

func (s *ToolService) sendToConversation(ctx context.Context, ownerSessionID string, conversation Conversation, message string) (Conversation, error) {
	message = strings.TrimSpace(message)
	if message == "" {
		return Conversation{}, fmt.Errorf("%w: message is required", ErrInvalidInput)
	}
	if conversation.ActiveTaskID != "" {
		steered, err := s.Supervisor.Steer(ctx, conversation.ID, message)
		if err == nil {
			return steered, nil
		}
		if !errors.Is(err, ErrConflict) {
			return Conversation{}, err
		}
		conversation, err = s.Supervisor.Conversation(ctx, conversation.ID)
		if err != nil {
			return Conversation{}, err
		}
	}
	admitted, _, err := s.admitFollowUp(ctx, ownerSessionID, conversation, message)
	return admitted, err
}

func resolveChildConfiguration(
	ctx context.Context,
	agentName, requested, activeModel, activeThinking string,
	resolve func(context.Context, string, string) (string, string, error),
) (string, string, string, error) {
	selector := requested
	if selector == "" {
		selector = activeModel
	}
	if resolve == nil {
		return selector, activeThinking, "", nil
	}
	model, thinking, err := resolve(ctx, selector, activeThinking)
	if err == nil {
		return model, thinking, "", nil
	}
	if requested == "" {
		return "", "", "", fmt.Errorf("resolve active child model %q: %w", activeModel, err)
	}
	fallbackModel, fallbackThinking, fallbackErr := resolve(ctx, activeModel, activeThinking)
	if fallbackErr != nil {
		return "", "", "", fmt.Errorf("resolve requested child model %q and active fallback %q: %w", requested, activeModel, errors.Join(err, fallbackErr))
	}
	warning := fmt.Sprintf("Subagent %q requested unavailable model %q; using active model %q.", agentName, requested, fallbackModel)
	return fallbackModel, fallbackThinking, warning, nil
}

func (s *ToolService) admitFollowUp(ctx context.Context, ownerSessionID string, conversation Conversation, message string) (Conversation, Task, error) {
	var retryOf TaskID
	if conversation.State == ConversationInterrupted {
		tasks, err := s.Supervisor.ListTasks(ctx, conversation.ID)
		if err != nil {
			return Conversation{}, Task{}, err
		}
		for index := len(tasks) - 1; index >= 0; index-- {
			if tasks[index].State == TaskInterrupted {
				retryOf = tasks[index].ID
				break
			}
		}
	}
	return s.Supervisor.Admit(ctx, Admission{
		OwnerSessionID: ownerSessionID, ConversationID: conversation.ID, ExpectedGeneration: conversation.Generation,
		Definition: conversation.Agent, CWD: conversation.CWD,
		Model: conversation.Model, ThinkingLevel: conversation.ThinkingLevel,
		Message: message, RetryOf: retryOf, Now: time.Now().UTC(),
	})
}

func (s *ToolService) message(ctx context.Context, ownerSessionID, agentName string, conversationID ConversationID, message string) (Conversation, Task, error) {
	conversation, err := s.resolveConversation(ctx, ownerSessionID, agentName, string(conversationID))
	if err != nil {
		return Conversation{}, Task{}, err
	}
	return s.admitFollowUp(ctx, ownerSessionID, conversation, message)
}

func (s *ToolService) inspect(ctx context.Context, ownerSessionID, agentName string, response *toolResponse) error {
	conversation, err := s.resolveModelConversation(ctx, ownerSessionID, agentName)
	if err != nil {
		return err
	}
	projected := projectModelConversation(conversation)
	response.Conversation = &projected
	return nil
}

func (s *ToolService) wait(ctx context.Context, ownerSessionID, agentName string, response *toolResponse) error {
	conversation, err := s.resolveModelConversation(ctx, ownerSessionID, agentName)
	if err != nil {
		return err
	}
	conversation, err = s.Supervisor.WaitConversation(ctx, conversation.ID)
	if err != nil {
		return err
	}
	projected := projectModelConversation(conversation)
	response.Conversation = &projected
	return nil
}

func (s *ToolService) cancel(ctx context.Context, ownerSessionID, agentName string, response *toolResponse) error {
	conversation, err := s.resolveModelConversation(ctx, ownerSessionID, agentName)
	if err != nil {
		return err
	}
	tasks, err := s.Supervisor.ListTasks(ctx, conversation.ID)
	if err != nil {
		return err
	}
	for _, task := range tasks {
		if task.State != TaskQueued && task.State != TaskRunning {
			continue
		}
		if _, cancelErr := s.Supervisor.Cancel(ctx, task.ID, task.CancellationGeneration, "canceled by parent"); cancelErr != nil && !errors.Is(cancelErr, ErrConflict) && !errors.Is(cancelErr, ErrNotCancelable) {
			return cancelErr
		}
	}
	conversation, err = s.Supervisor.Conversation(ctx, conversation.ID)
	if err != nil {
		return err
	}
	projected := projectModelConversation(conversation)
	response.Conversation = &projected
	return nil
}

func (s *ToolService) dismiss(ctx context.Context, ownerSessionID, agentName string, response *toolResponse) error {
	conversation, err := s.resolveModelConversation(ctx, ownerSessionID, agentName)
	if err != nil {
		return err
	}
	_, err = s.Supervisor.Dismiss(ctx, conversation.ID, conversation.Generation, "dismissed by parent")
	if err == nil {
		response.Dismissed = true
	}
	return err
}

func (s *ToolService) resolveModelConversation(ctx context.Context, ownerSessionID, agentName string) (Conversation, error) {
	agentName = strings.TrimSpace(agentName)
	if agentName == "" {
		return Conversation{}, fmt.Errorf("%w: agent is required", ErrInvalidInput)
	}
	conversation, err := s.Supervisor.ConversationByAgent(ctx, ownerSessionID, agentName)
	if err != nil {
		return Conversation{}, err
	}
	if conversation.OwnerSessionID != ownerSessionID || conversation.DismissedAt != nil {
		return Conversation{}, ErrNotFound
	}
	return conversation, nil
}

func (s *ToolService) resolveConversation(ctx context.Context, ownerSessionID, agentName, conversationID string) (Conversation, error) {
	if conversationID == "" && agentName == "" {
		return Conversation{}, fmt.Errorf("%w: agent or conversationId is required", ErrInvalidInput)
	}
	var conversation Conversation
	var err error
	if conversationID != "" {
		conversation, err = s.Supervisor.Conversation(ctx, ConversationID(conversationID))
	} else {
		conversation, err = s.Supervisor.ConversationByAgent(ctx, ownerSessionID, strings.TrimSpace(agentName))
	}
	if err != nil {
		return Conversation{}, err
	}
	if conversation.OwnerSessionID != ownerSessionID || conversation.DismissedAt != nil {
		return Conversation{}, ErrNotFound
	}
	return conversation, nil
}

// InspectResult is the bounded authoritative result of a direct inspect operation.
type InspectResult struct {
	Conversation *Conversation
	Task         *Task
	Tasks        []Task
}

// Start queues work from a non-model client using the same admission path as the tool.
func (s *ToolService) Start(ctx context.Context, owner string, catalog Catalog, agent, message string) (Conversation, Task, string, error) {
	return s.start(ctx, owner, catalog, agent, message)
}

// Message queues a follow-up in an existing conversation.
func (s *ToolService) Message(ctx context.Context, owner, agent string, conversationID ConversationID, message string) (Conversation, Task, error) {
	return s.message(ctx, owner, agent, conversationID, message)
}

// Inspect returns current state selected by agent, conversation, or task.
func (s *ToolService) Inspect(ctx context.Context, owner, agent string, conversationID ConversationID, taskID TaskID) (InspectResult, error) {
	if taskID != "" {
		task, err := s.Supervisor.Task(ctx, taskID)
		if err != nil || task.OwnerSessionID != owner {
			if err == nil {
				err = ErrNotFound
			}
			return InspectResult{}, err
		}
		conversation, err := s.Supervisor.Conversation(ctx, task.ConversationID)
		if err != nil {
			return InspectResult{}, err
		}
		return InspectResult{Conversation: &conversation, Task: &task}, nil
	}
	conversation, err := s.resolveConversation(ctx, owner, agent, string(conversationID))
	if err != nil {
		return InspectResult{}, err
	}
	tasks, err := s.Supervisor.ListTasks(ctx, conversation.ID)
	if len(tasks) > 20 {
		tasks = tasks[len(tasks)-20:]
	}
	return InspectResult{Conversation: &conversation, Tasks: tasks}, err
}

// Wait waits for a bounded interval and returns current state on timeout.
func (s *ToolService) Wait(ctx context.Context, owner string, taskID TaskID, timeout time.Duration) (Task, bool, error) {
	waitContext, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	task, err := s.Supervisor.WaitTask(waitContext, taskID)
	timedOut := errors.Is(err, context.DeadlineExceeded)
	if timedOut {
		task, err = s.Supervisor.Task(ctx, taskID)
	}
	if err == nil && task.OwnerSessionID != owner {
		err = ErrNotFound
	}
	return task, timedOut, err
}

// Cancel generation-safely requests cancellation of a task owned by the parent.
func (s *ToolService) Cancel(ctx context.Context, owner string, taskID TaskID) (Task, error) {
	task, err := s.Supervisor.Task(ctx, taskID)
	if err != nil || task.OwnerSessionID != owner {
		if err == nil {
			err = ErrNotFound
		}
		return Task{}, err
	}
	return s.Supervisor.Cancel(ctx, task.ID, task.CancellationGeneration, "canceled by client")
}

// Dismiss destructively resets one active conversation.
func (s *ToolService) Dismiss(ctx context.Context, owner, agent string, conversationID ConversationID) error {
	conversation, err := s.resolveConversation(ctx, owner, agent, string(conversationID))
	if err != nil {
		return err
	}
	_, err = s.Supervisor.Dismiss(ctx, conversation.ID, conversation.Generation, "dismissed by client")
	return err
}

var _ ParentToolFactory = (*ToolService)(nil)

func (s *ToolService) requestModel(ctx context.Context, ownerID string, catalog Catalog, call droids.ToolContext, arguments toolArguments, response *toolResponse) error {
	if s.Requests == nil {
		return ErrNotFound
	}
	definition, ok := catalog.Lookup(strings.TrimSpace(arguments.Agent))
	if !ok {
		return ErrNotFound
	}
	owner, err := s.Owners.SubagentOwner(ctx, ownerID)
	if err != nil {
		return err
	}
	if !owner.Persistent {
		return ErrTemporaryUnavailable
	}
	model, thinking, _, err := resolveChildConfiguration(ctx, definition.Name, definition.Model, owner.Model, owner.ThinkingLevel, s.ResolveConfiguration)
	if err != nil {
		return err
	}
	mode := arguments.Action
	admission := RequestAdmission{
		OwnerSessionID: ownerID, RecipientName: definition.Name, NewRecipient: &definition,
		CWD: owner.CWD, Model: model, ThinkingLevel: thinking,
		CallIdentity: siblingCallIdentity(call), DeliveryMode: mode, Message: arguments.Message,
	}
	request, err := s.Supervisor.SendRequest(ctx, admission)
	if err != nil {
		return err
	}
	response.Receipt, response.RequestState = request.ID, request.State
	if mode == "send" {
		return nil
	}
	wait, cancel := context.WithDeadline(ctx, request.DeadlineAt)
	defer cancel()
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	for request.State == RequestOpen {
		select {
		case <-wait.Done():
			return fmt.Errorf("request %s is still pending: %w", request.ID, wait.Err())
		case <-ticker.C:
			request, err = s.Requests.InspectSubagentRequest(wait, ownerID, "", request.ID)
			if err != nil {
				return err
			}
		}
	}
	response.RequestState, response.Reply = request.State, request.Reply
	if request.State != RequestReplied {
		return fmt.Errorf("subagent request %s: %s", request.State, request.Failure)
	}
	return nil
}
