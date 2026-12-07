package server

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/attachment"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/modelimage"
	kitsession "github.com/akonwi/kit/internal/session"
)

const maxAttachmentRequestBytes = protocol.MaxImageAttachmentBytes + 64<<10

type attachmentService interface {
	Put(context.Context, string, attachment.PutInput) (protocol.AttachmentInfo, error)
	Open(context.Context, string, string) (protocol.AttachmentInfo, io.ReadCloser, error)
	Resolve(context.Context, string, []string) (protocol.AttachmentResolution, error)
}

type runtimeAttachmentService struct {
	manager *kitsession.Manager
	store   attachment.Store
}

func (service runtimeAttachmentService) Put(ctx context.Context, sessionID string, input attachment.PutInput) (protocol.AttachmentInfo, error) {
	release, err := service.manager.BeginSessionOperation(ctx, sessionID)
	if err != nil {
		return protocol.AttachmentInfo{}, err
	}
	defer release()
	input.SessionID = sessionID
	record, err := service.store.Put(ctx, input)
	if err != nil {
		return protocol.AttachmentInfo{}, err
	}
	return projectAttachment(record), nil
}

func (service runtimeAttachmentService) Open(ctx context.Context, sessionID, id string) (protocol.AttachmentInfo, io.ReadCloser, error) {
	release, err := service.manager.BeginSessionOperation(ctx, sessionID)
	if err != nil {
		return protocol.AttachmentInfo{}, nil, err
	}
	record, content, err := service.store.Open(ctx, sessionID, id)
	if err != nil {
		release()
		return protocol.AttachmentInfo{}, nil, err
	}
	return projectAttachment(record), &sessionAttachmentReader{ReadCloser: content, release: release}, nil
}

func (service runtimeAttachmentService) Resolve(ctx context.Context, sessionID string, ids []string) (protocol.AttachmentResolution, error) {
	release, err := service.manager.BeginSessionOperation(ctx, sessionID)
	if err != nil {
		return protocol.AttachmentResolution{}, err
	}
	defer release()
	return resolveAttachmentMetadata(ctx, sessionID, ids, service.store.Stat)
}

type sessionAttachmentReader struct {
	io.ReadCloser
	release func()
	once    sync.Once
}

func (reader *sessionAttachmentReader) Close() error {
	err := reader.ReadCloser.Close()
	reader.once.Do(reader.release)
	return err
}

func resolveAttachmentMetadata(ctx context.Context, sessionID string, ids []string, stat func(context.Context, string, string) (attachment.Record, error)) (protocol.AttachmentResolution, error) {
	resolution := protocol.AttachmentResolution{Attachments: make([]protocol.AttachmentInfo, 0, len(ids))}
	for _, id := range ids {
		record, err := stat(ctx, sessionID, id)
		if err != nil {
			if errors.Is(err, attachment.ErrNotFound) {
				resolution.MissingAttachmentIDs = append(resolution.MissingAttachmentIDs, id)
				continue
			}
			return protocol.AttachmentResolution{}, err
		}
		resolution.Attachments = append(resolution.Attachments, projectAttachment(record))
	}
	return resolution, nil
}

func projectAttachment(record attachment.Record) protocol.AttachmentInfo {
	return protocol.AttachmentInfo{
		ID: record.ID, SessionID: record.SessionID, Filename: record.Filename, MediaType: record.MediaType,
		Size: record.Size, SHA256: record.SHA256, CreatedAt: record.CreatedAt.Format(time.RFC3339Nano),
		Width: record.Width, Height: record.Height,
	}
}

func registerAttachmentRoutes(mux *http.ServeMux, service attachmentService) {
	httpapi.HandleRaw(mux, httpapi.ResolveAttachments, func(writer http.ResponseWriter, request *http.Request) {
		var input protocol.AttachmentResolutionInput
		if err := decodeSessionJSON(writer, request, &input); err != nil {
			writeSessionError(writer, err)
			return
		}
		if err := input.Validate(); err != nil {
			writeSessionError(writer, fmt.Errorf("%w: %v", errInvalidSessionRequest, err))
			return
		}
		result, err := service.Resolve(request.Context(), request.PathValue("sessionID"), input.AttachmentIDs)
		if err != nil {
			writeAttachmentError(writer, err)
			return
		}
		if err := result.Validate(request.PathValue("sessionID"), input.AttachmentIDs); err != nil {
			writeSessionError(writer, fmt.Errorf("invalid attachment resolution: %w", err))
			return
		}
		writeJSON(writer, http.StatusOK, result)
	})

	httpapi.HandleRaw(mux, httpapi.UploadAttachment, func(writer http.ResponseWriter, request *http.Request) {
		input, err := multipartAttachment(writer, request, maxAttachmentRequestBytes, inspectAttachment)
		if err != nil {
			writeAttachmentError(writer, err)
			return
		}
		defer input.close()
		result, err := service.Put(request.Context(), request.PathValue("sessionID"), input.PutInput)
		if err != nil {
			writeAttachmentError(writer, err)
			return
		}
		if err := result.Validate(); err != nil {
			writeSessionError(writer, fmt.Errorf("invalid attachment result: %w", err))
			return
		}
		writeJSON(writer, http.StatusCreated, result)
	})

	httpapi.HandleRaw(mux, httpapi.ReadAttachment, func(writer http.ResponseWriter, request *http.Request) {
		info, content, err := service.Open(request.Context(), request.PathValue("sessionID"), request.PathValue("attachmentID"))
		if err != nil {
			writeAttachmentError(writer, err)
			return
		}
		defer content.Close()
		if err := info.Validate(); err != nil {
			writeSessionError(writer, fmt.Errorf("invalid attachment metadata: %w", err))
			return
		}
		writer.Header().Set("Content-Type", info.MediaType)
		writer.Header().Set("Content-Length", strconv.FormatInt(info.Size, 10))
		writer.Header().Set("ETag", `"sha256:`+info.SHA256+`"`)
		writer.Header().Set("X-Kit-Attachment-ID", info.ID)
		writer.Header().Set("X-Kit-Session-ID", info.SessionID)
		writer.Header().Set("X-Kit-Attachment-Created-At", info.CreatedAt)
		writer.Header().Set("X-Kit-Image-Width", strconv.Itoa(info.Width))
		writer.Header().Set("X-Kit-Image-Height", strconv.Itoa(info.Height))
		writer.Header().Set("Content-Disposition", mime.FormatMediaType("inline", map[string]string{"filename": info.Filename}))
		// Attachment bytes are user content. A browser that opens one
		// directly must neither sniff another type nor run it with the
		// server's origin.
		writer.Header().Set("Content-Security-Policy", attachmentContentSecurityPolicy)
		writer.Header().Set("X-Content-Type-Options", "nosniff")
		writer.WriteHeader(http.StatusOK)
		_, _ = io.Copy(writer, content)
	})
}

type multipartAttachmentInput struct {
	attachment.PutInput
	close func()
}

func multipartAttachment(writer http.ResponseWriter, request *http.Request, limit int64,
	inspect func(string, io.Reader) (attachment.PutInput, error)) (multipartAttachmentInput, error) {
	request.Body = http.MaxBytesReader(writer, request.Body, limit)
	mediaType, parameters, err := mime.ParseMediaType(request.Header.Get("Content-Type"))
	if err != nil || mediaType != "multipart/form-data" || parameters["boundary"] == "" {
		return multipartAttachmentInput{}, fmt.Errorf("%w: attachment upload must be multipart/form-data", errInvalidSessionRequest)
	}
	if err := request.ParseMultipartForm(protocol.MaxTextAttachmentBytes); err != nil {
		return multipartAttachmentInput{}, err
	}
	form := request.MultipartForm
	files := form.File["file"]
	if len(files) != 1 || len(form.File) != 1 || len(form.Value) != 0 || files[0].Filename == "" {
		_ = form.RemoveAll()
		return multipartAttachmentInput{}, fmt.Errorf("%w: attachment upload requires exactly one file part", errInvalidSessionRequest)
	}
	part, err := files[0].Open()
	if err != nil {
		_ = form.RemoveAll()
		return multipartAttachmentInput{}, err
	}
	cleanup := func() { _ = part.Close(); _ = form.RemoveAll() }
	input, err := inspect(files[0].Filename, part)
	if err != nil {
		cleanup()
		return multipartAttachmentInput{}, err
	}
	return multipartAttachmentInput{PutInput: input, close: cleanup}, nil
}

func registerVideoRoutes(mux *http.ServeMux, service attachmentService) {
	httpapi.HandleRaw(mux, httpapi.UploadVideo, func(writer http.ResponseWriter, request *http.Request) {
		input, err := multipartAttachment(writer, request, protocol.MaxVideoAttachmentBytes+64<<10,
			func(name string, data io.Reader) (attachment.PutInput, error) {
				return attachment.InspectVideo(name, data), nil
			})
		if err != nil {
			writeAttachmentError(writer, err)
			return
		}
		defer input.close()
		stored, err := service.Put(request.Context(), request.PathValue("sessionID"), input.PutInput)
		if err != nil {
			writeAttachmentError(writer, err)
			return
		}
		info := protocol.VideoInfo(stored)
		if err := info.Validate(); err != nil {
			writeSessionError(writer, fmt.Errorf("invalid video metadata: %w", err))
			return
		}
		writer.Header().Set("Cache-Control", "private, no-store")
		writeJSON(writer, http.StatusCreated, info)
	})
	httpapi.HandleRaw(mux, httpapi.ReadVideo, func(writer http.ResponseWriter, request *http.Request) {
		stored, content, err := service.Open(request.Context(), request.PathValue("sessionID"), request.PathValue("attachmentID"))
		if err != nil {
			writeAttachmentError(writer, err)
			return
		}
		defer content.Close()
		if err := protocol.VideoInfo(stored).Validate(); err != nil {
			writeSessionError(writer, fmt.Errorf("invalid video metadata: %w", err))
			return
		}
		writer.Header().Set("Content-Type", attachment.VideoMediaType)
		writer.Header().Set("Content-Length", strconv.FormatInt(stored.Size, 10))
		writer.Header().Set("ETag", `"sha256:`+stored.SHA256+`"`)
		writer.Header().Set("X-Kit-Attachment-ID", stored.ID)
		writer.Header().Set("X-Kit-Session-ID", stored.SessionID)
		writer.Header().Set("X-Kit-Attachment-Created-At", stored.CreatedAt)
		writer.Header().Set("X-Kit-Image-Width", strconv.Itoa(stored.Width))
		writer.Header().Set("X-Kit-Image-Height", strconv.Itoa(stored.Height))
		writer.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": stored.Filename}))
		writer.Header().Set("Cache-Control", "private, no-store")
		writer.Header().Set("Content-Security-Policy", attachmentContentSecurityPolicy)
		writer.Header().Set("X-Content-Type-Options", "nosniff")
		writer.WriteHeader(http.StatusOK)
		_, _ = io.Copy(writer, content)
	})
}

// attachmentContentSecurityPolicy sandboxes attachment content in a unique
// origin and lets it load nothing.
const attachmentContentSecurityPolicy = "sandbox; default-src 'none'"

func inspectAttachment(filename string, content io.Reader) (attachment.PutInput, error) {
	reader := bufio.NewReader(content)
	header, err := reader.Peek(512)
	if err != nil && !errors.Is(err, io.EOF) && !errors.Is(err, bufio.ErrBufferFull) {
		return attachment.PutInput{}, fmt.Errorf("read attachment header: %w", err)
	}
	if len(header) == 0 {
		return attachment.PutInput{}, fmt.Errorf("%w: attachment is empty", attachment.ErrInvalidInput)
	}
	mediaType := http.DetectContentType(header)
	input := attachment.PutInput{Filename: filename, Content: reader, MediaType: mediaType}
	if strings.HasPrefix(mediaType, "text/plain") {
		input.MediaType = "text/plain"
		input.MaxBytes = protocol.MaxTextAttachmentBytes
		input.Validate = func(staged io.ReadSeeker) error {
			data, err := io.ReadAll(staged)
			if err != nil {
				return err
			}
			if !utf8.Valid(data) || bytes.IndexByte(data, 0) >= 0 {
				return errors.New("text attachment must be valid UTF-8 without NUL")
			}
			return nil
		}
		return input, nil
	}
	if mediaType != "image/png" && mediaType != "image/jpeg" && mediaType != "image/gif" && mediaType != "image/webp" {
		return attachment.PutInput{}, fmt.Errorf("%w: unsupported attachment type %q", attachment.ErrInvalidInput, mediaType)
	}

	return attachment.InspectImage(filename, reader, modelimage.Limits())
}

func writeAttachmentError(writer http.ResponseWriter, err error) {
	var maxBytesError *http.MaxBytesError
	switch {
	case errors.Is(err, attachment.ErrNotFound):
		httpapi.WriteError(writer, httpapi.NewAPIError(http.StatusNotFound, httpapi.ErrorNotFound, "attachment not found", nil))
	case errors.As(err, &maxBytesError), errors.Is(err, attachment.ErrTooLarge):
		httpapi.WriteError(writer, httpapi.NewAPIError(http.StatusRequestEntityTooLarge, httpapi.ErrorLimitExceeded, "attachment is too large", nil))
	case errors.Is(err, attachment.ErrInvalidInput):
		httpapi.WriteError(writer, httpapi.NewAPIError(http.StatusBadRequest, httpapi.ErrorInvalidRequest, "invalid attachment", nil))
	default:
		writeSessionError(writer, err)
	}
}
