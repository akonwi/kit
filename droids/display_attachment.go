package droids

import "fmt"

func validateDisplayAttachment(value DisplayAttachmentInput) error {
	if value.AttachmentID == "" || value.Filename == "" {
		return fmt.Errorf("droids: display attachment reference is incomplete")
	}
	if _, err := validateMediaType(value.MediaType); err != nil {
		return fmt.Errorf("droids: invalid display attachment media type: %w", err)
	}
	return nil
}

func modelInputContent(content []InputContent) []InputContent {
	for index, block := range content {
		if _, ok := block.(DisplayAttachmentInput); !ok {
			continue
		}
		visible := append(make([]InputContent, 0, len(content)-1), content[:index]...)
		for _, tail := range content[index+1:] {
			if _, display := tail.(DisplayAttachmentInput); !display {
				visible = append(visible, tail)
			}
		}
		return visible
	}
	return content
}

func modelMessages(messages []Message) []Message {
	var projected []Message
	for index, message := range messages {
		var changed bool
		var visible Message
		switch value := message.(type) {
		case UserMessage:
			content := modelInputContent(value.Content)
			changed = len(content) != len(value.Content)
			value.Content = content
			if len(content) != 0 {
				visible = value
			}
		case ContextMessage:
			content := modelInputContent(value.Content)
			changed = len(content) != len(value.Content)
			value.Content = content
			if len(content) != 0 {
				visible = value
			}
		}
		if changed && projected == nil {
			projected = make([]Message, 0, len(messages))
			projected = append(projected, messages[:index]...)
		}
		if projected != nil {
			if !changed {
				projected = append(projected, message)
			} else if visible != nil {
				projected = append(projected, visible)
			}
		}
	}
	if projected == nil {
		return messages
	}
	return projected
}
