import Testing

/// Waits for `condition`, however long a busy machine takes to get there.
/// The limit only ends a test whose condition never comes true.
@MainActor func eventually(sourceLocation: SourceLocation = #_sourceLocation,
                           _ condition: @MainActor () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !(await condition()) {
        try #require(ContinuousClock.now < deadline, "The condition never came true", sourceLocation: sourceLocation)
        try await Task.sleep(for: .milliseconds(5))
    }
}
