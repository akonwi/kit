package httpapi

// Catalog returns the currently migrated session operations in stable order.
func Catalog() []Descriptor {
	return []Descriptor{
		ListSessions.Describe(), GetSessionActivity.Describe(), CreateSession.Describe(), GetSession.Describe(), RenameSession.Describe(), DeleteSession.Describe(), DisposeTemporarySession.Describe(), ForkSession.Describe(), ChangeSessionCWD.Describe(), ConfigureSession.Describe(), CompactSession.Describe(), ReloadSession.Describe(),
		GetScratchpad.Describe(), UpdateScratchpad.Describe(),
		ListTerminals.Describe(), CreateTerminal.Describe(), WarmTerminal.Describe(), DeleteTerminal.Describe(), AttachTerminal.Describe(),
		ListDiffTargets.Describe(), ObserveDiff.Describe(), ObserveWorkingTree.Describe(), ReadFileDiff.Describe(),
		ListAnnotations.Describe(), CreateAnnotation.Describe(), UpdateAnnotation.Describe(), DeleteAnnotation.Describe(),
		GetBashHistory.Describe(), StartBash.Describe(), GetBash.Describe(), AbortBash.Describe(),
		QueryBackgroundTasks.Describe(), GetBackgroundTask.Describe(), CancelBackgroundTask.Describe(), ReadBackgroundTaskLog.Describe(),
		UploadAttachment.Describe(), ResolveAttachments.Describe(), ReadAttachment.Describe(), UploadVideo.Describe(), ReadVideo.Describe(),
		ConfigureSubagent.Describe(), GetSubagentEvents.Describe(), GetSubagentTranscript.Describe(), OperateSubagent.Describe(),
		GetHealth.Describe(), Shutdown.Describe(), ShutdownIfIdle.Describe(), ListModels.Describe(), RefreshModels.Describe(),
		RedeemPairing.Describe(), CreatePairing.Describe(), ListDevices.Describe(), RevokeDevice.Describe(),
		ListProviders.Describe(), StartProviderLogin.Describe(), GetProviderLogin.Describe(), SubmitProviderLoginAuthorization.Describe(),
		CancelProviderLogin.Describe(), SetProviderAPIKey.Describe(), DeleteProviderCredentials.Describe(),
		GetServerSettings.Describe(), UpdateServerSettings.Describe(),
		GetWorkspace.Describe(), ListWorkspaceDirectory.Describe(), DownloadFile.Describe(), CheckFile.Describe(), GetSessionFileIndex.Describe(),
		GetSessionVCS.Describe(), StreamSessionVCS.Describe(), StreamSessionPullRequest.Describe(),
		RevealView.Describe(), StreamViewReveals.Describe(),
		ExecutePluginCommand.Describe(), StreamPluginToasts.Describe(), AttachClientPlugin.Describe(), DetachClientPlugin.Describe(), CompleteClientPluginCall.Describe(),
		SubmitPrompt.Describe(), StartPrompt.Describe(), StartPromptCommand.Describe(), SubmitPromptCommand.Describe(), Prompt.Describe(),
		RestoreTurnFollowUps.Describe(), PromoteTurnFollowUps.Describe(),
		GetTurn.Describe(), AbortTurn.Describe(), RespondInteraction.Describe(),
		GetMessagePage.Describe(), GetTranscriptPage.Describe(), GetSessionEventPage.Describe(), StreamSessionEvents.Describe(),
		StreamServerEvents.Describe(), LookupSessionDeletions.Describe(), StreamSessionCatalogEvents.Describe(),
	}
}
