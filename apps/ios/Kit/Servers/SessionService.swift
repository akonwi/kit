import KitClient

/// Everything a live or stubbed Kit server provides to the iOS app.
///
/// Individual stores and views still depend only on the focused protocols they
/// call; this protocol is the single seam where a server's client enters the
/// app from `SessionsNetwork`.
protocol SessionService:
    TranscriptPagingClient,
    SessionSendClient,
    SessionActionsClient,
    SubagentFocusClient,
    SessionVCSClient,
    SessionPullRequestClient,
    ScratchpadClient,
    DiffClient,
    FileBrowsingClient,
    AttachmentClient,
    BackgroundTaskClient,
    BashClient,
    NewSessionServer,
    SessionDeletionWatchingClient
{}

extension ServerClient: SessionService {}
