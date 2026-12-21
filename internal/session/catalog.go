package session

// CatalogChanges returns the current invalidation channel for the persisted
// session list after changes made through this Manager. Capture it before
// calling List, then wait for it to close or for your context to end. On close,
// repeat with a fresh channel and list.
// The signal is shared by all callers and may coalesce multiple changes; it
// does not report which session changed or guarantee a different list for a
// particular filter. Temporary sessions and transcript updates are excluded.
// Shutdown closes the current channel without replacing it; subsequent calls
// return nil.
func (m *Manager) CatalogChanges() <-chan struct{} {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed {
		return nil
	}
	if m.catalogChanged == nil {
		m.catalogChanged = make(chan struct{})
	}
	return m.catalogChanged
}

// signalCatalogChanged invalidates the list after a persisted write is visible.
// It never waits for subscribers. The caller must not hold m.mu.
func (m *Manager) signalCatalogChanged() {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.catalogChanged != nil {
		close(m.catalogChanged)
		m.catalogChanged = make(chan struct{})
	}
}
