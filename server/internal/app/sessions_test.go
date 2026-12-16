package app

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// ageSession rewrites a stored session so a test can stand at a later date.
func ageSession(t *testing.T, s *Server, token string, change func(*Session)) {
	t.Helper()
	s.store.lock()
	defer s.store.unlock()
	session, ok := s.store.s.Sessions[token]
	if !ok {
		t.Fatal("session is missing")
	}
	change(&session)
	s.store.s.Sessions[token] = session
}

func storedSession(s *Server, token string) Session {
	s.store.lock()
	defer s.store.unlock()
	return s.store.s.Sessions[token]
}

func TestSignInLastsThirtyDaysWithoutUse(t *testing.T) {
	s, _ := fixture(t)
	before := time.Now()
	response := request(s.Handler(), http.MethodPost, "/v1/login", "", `{"email":"a@example.com","password":"correct-horse-battery"}`)
	var body struct {
		ExpiresAt time.Time `json:"expiresAt"`
	}
	if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil || response.Code != http.StatusOK {
		t.Fatalf("login = %d %s", response.Code, response.Body)
	}
	if lifetime := body.ExpiresAt.Sub(before); lifetime < sessionIdleTTL-time.Minute || lifetime > sessionIdleTTL+time.Minute {
		t.Fatalf("session lifetime = %s, want %s", lifetime, sessionIdleTTL)
	}
}

func TestUsingASessionKeepsItSignedIn(t *testing.T) {
	s, _ := fixture(t)
	token := login(t, s)
	now := time.Now().UTC()
	// Last used 29 days ago: one day of idle time is left.
	ageSession(t, s, token, func(session *Session) {
		session.CreatedAt = now.Add(-29 * 24 * time.Hour)
		session.ExpiresAt = now.Add(24 * time.Hour)
	})
	if response := request(s.Handler(), http.MethodGet, "/v1/me", token, ""); response.Code != http.StatusOK {
		t.Fatalf("me = %d %s", response.Code, response.Body)
	}
	if left := storedSession(s, token).ExpiresAt.Sub(now); left < sessionIdleTTL-time.Minute {
		t.Fatalf("session has %s left after use, want about %s", left, sessionIdleTTL)
	}
	// The renewed deadline must survive an API restart.
	reopened, err := OpenStore(s.store.path)
	if err != nil {
		t.Fatal(err)
	}
	if left := reopened.s.Sessions[token].ExpiresAt.Sub(now); left < sessionIdleTTL-time.Minute {
		t.Fatalf("reopened session has %s left, want about %s", left, sessionIdleTTL)
	}
}

func TestIdleSessionExpires(t *testing.T) {
	s, _ := fixture(t)
	token := login(t, s)
	ageSession(t, s, token, func(session *Session) { session.ExpiresAt = time.Now().Add(-time.Second) })
	for range 2 {
		if response := request(s.Handler(), http.MethodGet, "/v1/me", token, ""); response.Code != http.StatusUnauthorized {
			t.Fatalf("expired session = %d, want 401", response.Code)
		}
	}
}

func TestSessionCannotBeRenewedPastItsMaximumAge(t *testing.T) {
	s, _ := fixture(t)
	token := login(t, s)
	now := time.Now().UTC()
	created := now.Add(-sessionMaxAge + 10*24*time.Hour)
	ageSession(t, s, token, func(session *Session) {
		session.CreatedAt = created
		session.ExpiresAt = now.Add(5 * 24 * time.Hour)
	})
	if response := request(s.Handler(), http.MethodGet, "/v1/me", token, ""); response.Code != http.StatusOK {
		t.Fatalf("me = %d %s", response.Code, response.Body)
	}
	if got, want := storedSession(s, token).ExpiresAt, created.Add(sessionMaxAge); !got.Equal(want) {
		t.Fatalf("expiry = %s, want the maximum age %s", got, want)
	}
}

func TestSessionFromBeforeRenewalIsUpgradedInPlace(t *testing.T) {
	s, _ := fixture(t)
	token := login(t, s)
	now := time.Now().UTC()
	// Issued five days ago by a server that recorded only a seven-day expiry.
	ageSession(t, s, token, func(session *Session) {
		session.CreatedAt = time.Time{}
		session.ExpiresAt = now.Add(2 * 24 * time.Hour)
	})
	if response := request(s.Handler(), http.MethodGet, "/v1/me", token, ""); response.Code != http.StatusOK {
		t.Fatalf("me = %d %s", response.Code, response.Body)
	}
	session := storedSession(s, token)
	if want := now.Add(-5 * 24 * time.Hour); !session.CreatedAt.Equal(want) {
		t.Fatalf("created = %s, want %s", session.CreatedAt, want)
	}
	if left := session.ExpiresAt.Sub(now); left < sessionIdleTTL-time.Minute {
		t.Fatalf("session has %s left, want about %s", left, sessionIdleTTL)
	}
}

func TestSessionRenewalIsWrittenAtMostOncePerInterval(t *testing.T) {
	now := time.Now().UTC()
	session := newSession("user", now)
	if _, changed := session.renewed(now.Add(sessionRenewInterval - time.Second)); changed {
		t.Fatal("a session used again within the interval should not be rewritten")
	}
	if renewed, changed := session.renewed(now.Add(sessionRenewInterval)); !changed || !renewed.ExpiresAt.After(session.ExpiresAt) {
		t.Fatal("a session used after the interval should be renewed")
	}
}

func TestFailedRenewalDoesNotSignAnyoneOut(t *testing.T) {
	s, _ := fixture(t)
	token := login(t, s)
	expires := time.Now().UTC().Add(24 * time.Hour)
	ageSession(t, s, token, func(session *Session) { session.ExpiresAt = expires })
	// A path under a regular file cannot be written.
	blocker := filepath.Join(t.TempDir(), "blocker")
	if err := os.WriteFile(blocker, nil, 0600); err != nil {
		t.Fatal(err)
	}
	s.store.path = filepath.Join(blocker, "data.json")
	if response := request(s.Handler(), http.MethodGet, "/v1/me", token, ""); response.Code != http.StatusOK {
		t.Fatalf("me = %d, want the still-valid session to keep working", response.Code)
	}
	if got := storedSession(s, token).ExpiresAt; !got.Equal(expires) {
		t.Fatalf("expiry = %s, want the unsaved renewal undone (%s)", got, expires)
	}
}
