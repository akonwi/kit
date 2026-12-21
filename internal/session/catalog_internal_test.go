package session

import (
	"context"
	"errors"
	"testing"
	"testing/synctest"
)

func TestCatalogSubscriptionOverflow(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		manager := &Manager{}
		lagging := manager.SubscribeCatalog()
		active := manager.SubscribeCatalog()
		update := CatalogChange{Kind: CatalogSessionUpdated, ID: "session_a"}
		requireNext := func(sub *CatalogSubscription, want CatalogChange) {
			t.Helper()
			if got, err := sub.Next(t.Context()); err != nil || got != want {
				t.Fatalf("Next() = %+v, %v; want %+v", got, err, want)
			}
		}
		for range retainedCatalogChanges + 1 {
			manager.publishCatalog(update)
			requireNext(active, update)
		}
		requireNext(lagging, CatalogChange{Kind: CatalogResync})
		// A subscription starts at the live edge, not at the head of the ring.
		ctx, cancel := context.WithCancel(t.Context())
		result := make(chan error, 1)
		newSub := manager.SubscribeCatalog()
		go func() {
			_, err := newSub.Next(ctx)
			result <- err
		}()
		synctest.Wait()
		cancel()
		if err := <-result; !errors.Is(err, context.Canceled) {
			t.Fatalf("new subscription Next() = %v, want context.Canceled", err)
		}

		// A write after overflow wakes a waiting subscriber at its new cursor.
		go func() {
			// Wait for the reader to block on the catalog channel.
			synctest.Wait()
			manager.publishCatalog(update)
		}()
		requireNext(lagging, update)
	})
}
