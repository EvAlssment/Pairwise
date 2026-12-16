package app

import (
	"log"
	"time"
)

// A session stays signed in while it is used and ends after a month without
// use. Every session also ends at a fixed age however busy it is, so a copied
// token cannot be kept alive forever. Signing out, changing or resetting a
// password, and disabling an account still end sessions immediately.
const (
	sessionIdleTTL = 30 * 24 * time.Hour
	sessionMaxAge  = 180 * 24 * time.Hour
	// Clients poll every few seconds; move the deadline at most once a day so
	// authentication stays read-only for nearly every request.
	sessionRenewInterval = 24 * time.Hour
	// Sessions issued before renewal existed recorded only an expiry, always
	// this long after sign-in.
	legacySessionTTL = 7 * 24 * time.Hour
)

func newSession(userID string, now time.Time) Session {
	return Session{UserID: userID, CreatedAt: now, ExpiresAt: now.Add(sessionIdleTTL)}
}

// renewed returns the session with a full idle period from now, capped at its
// maximum age, and whether that is worth saving.
func (session Session) renewed(now time.Time) (Session, bool) {
	if session.CreatedAt.IsZero() {
		session.CreatedAt = session.ExpiresAt.Add(-legacySessionTTL)
		// An older server drops createdAt but keeps a renewed expiry, which
		// would put sign-in in the future after rolling forward again.
		if session.CreatedAt.After(now) {
			session.CreatedAt = now
		}
	}
	expires := now.Add(sessionIdleTTL)
	if limit := session.CreatedAt.Add(sessionMaxAge); expires.After(limit) {
		expires = limit
	}
	if expires.Sub(session.ExpiresAt) < sessionRenewInterval {
		return session, false
	}
	session.ExpiresAt = expires
	return session, true
}

// renewSessionLocked extends a session that was just used. A failed write
// leaves the previous deadline in place: the session is still valid, and the
// next request tries again.
func (s *Server) renewSessionLocked(token string, session Session, now time.Time) {
	renewed, changed := session.renewed(now)
	if !changed {
		return
	}
	s.store.s.Sessions[token] = renewed
	if err := s.store.save(); err != nil {
		s.store.s.Sessions[token] = session
		log.Print("could not save session renewal")
	}
}
