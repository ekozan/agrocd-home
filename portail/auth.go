package main

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"errors"
	"log/slog"
	"net/http"
	"net/url"
	"slices"
	"sync"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"golang.org/x/oauth2"
)

// Claim où Zitadel place les rôles du projet : {"admin": {"<org>": "<domaine>"}}.
const rolesClaim = "urn:zitadel:iam:org:project:roles"

const (
	loginTTL   = 10 * time.Minute
	sessionTTL = 12 * time.Hour
)

// auth gère la connexion OIDC (code flow + PKCE, client public sans secret).
type auth struct {
	issuer   string
	clientID string
	baseURL  string
	jar      *cookieJar
	client   *http.Client

	mu       sync.Mutex
	provider *oidc.Provider
	endURL   string
}

// discover lit la configuration OIDC au premier besoin : le portail démarre
// donc même si Zitadel est arrêté.
func (a *auth) discover() (*oidc.Provider, string, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.provider != nil {
		return a.provider, a.endURL, nil
	}
	p, err := oidc.NewProvider(a.context(context.Background()), a.issuer)
	if err != nil {
		return nil, "", err
	}
	var meta struct {
		EndSession string `json:"end_session_endpoint"`
	}
	if err := p.Claims(&meta); err != nil {
		return nil, "", err
	}
	a.provider, a.endURL = p, meta.EndSession
	return p, a.endURL, nil
}

func (a *auth) context(ctx context.Context) context.Context {
	return oidc.ClientContext(ctx, a.client)
}

func (a *auth) oauth(p *oidc.Provider) *oauth2.Config {
	return &oauth2.Config{
		ClientID:    a.clientID,
		Endpoint:    p.Endpoint(),
		RedirectURL: a.baseURL + "/oidc/callback",
		Scopes:      []string{oidc.ScopeOpenID, "profile", "email"},
	}
}

func (a *auth) login(w http.ResponseWriter, r *http.Request) {
	p, _, err := a.discover()
	if err != nil {
		slog.Error("découverte OIDC", "err", err)
		http.Error(w, "Le serveur d'identité ne répond pas. Réessayez dans un instant.", http.StatusBadGateway)
		return
	}
	st := loginState{State: rand.Text(), Nonce: rand.Text(), Verifier: oauth2.GenerateVerifier()}
	if err := a.jar.set(w, loginCookie, st, loginTTL); err != nil {
		slog.Error("cookie de connexion", "err", err)
		http.Error(w, "Erreur interne.", http.StatusInternalServerError)
		return
	}
	http.Redirect(w, r, a.oauth(p).AuthCodeURL(st.State,
		oidc.Nonce(st.Nonce), oauth2.S256ChallengeOption(st.Verifier)), http.StatusFound)
}

func (a *auth) callback(w http.ResponseWriter, r *http.Request) {
	var st loginState
	ok := a.jar.get(r, loginCookie, &st)
	clearCookie(w, loginCookie)
	if !ok || subtle.ConstantTimeCompare([]byte(st.State), []byte(r.FormValue("state"))) != 1 {
		http.Error(w, "Connexion expirée ou invalide. Revenez à l'accueil et réessayez.", http.StatusBadRequest)
		return
	}
	s, err := a.exchange(r, st)
	if err != nil {
		slog.Warn("connexion refusée", "err", err)
		http.Error(w, "Connexion refusée.", http.StatusUnauthorized)
		return
	}
	if err := a.jar.set(w, sessionCookie, s, sessionTTL); err != nil {
		slog.Error("cookie de session", "err", err)
		http.Error(w, "Erreur interne.", http.StatusInternalServerError)
		return
	}
	http.Redirect(w, r, "/", http.StatusFound)
}

func (a *auth) exchange(r *http.Request, st loginState) (*Session, error) {
	if e := r.FormValue("error"); e != "" {
		return nil, errors.New("réponse du serveur d'identité : " + e)
	}
	p, _, err := a.discover()
	if err != nil {
		return nil, err
	}
	ctx := a.context(r.Context())
	tok, err := a.oauth(p).Exchange(ctx, r.FormValue("code"), oauth2.VerifierOption(st.Verifier))
	if err != nil {
		return nil, err
	}
	raw, ok := tok.Extra("id_token").(string)
	if !ok {
		return nil, errors.New("réponse sans id_token")
	}
	idt, err := p.Verifier(&oidc.Config{ClientID: a.clientID}).Verify(ctx, raw)
	if err != nil {
		return nil, err
	}
	if subtle.ConstantTimeCompare([]byte(idt.Nonce), []byte(st.Nonce)) != 1 {
		return nil, errors.New("nonce différent")
	}
	var claims map[string]any
	if err := idt.Claims(&claims); err != nil {
		return nil, err
	}
	s := &Session{Name: idt.Subject}
	for _, k := range []string{"name", "preferred_username", "email"} {
		if v, _ := claims[k].(string); v != "" {
			s.Name = v
			break
		}
	}
	if roles, ok := claims[rolesClaim].(map[string]any); ok {
		for role := range roles {
			s.Roles = append(s.Roles, role)
		}
		slices.Sort(s.Roles)
	}
	return s, nil
}

// logout ferme la session du portail puis celle de Zitadel ; sans la seconde,
// « Se connecter » reconnecterait sans rien demander.
func (a *auth) logout(w http.ResponseWriter, r *http.Request) {
	clearCookie(w, sessionCookie)
	target := "/"
	if _, end, err := a.discover(); err == nil && end != "" {
		target = end + "?" + url.Values{
			"client_id":                {a.clientID},
			"post_logout_redirect_uri": {a.baseURL + "/"},
		}.Encode()
	}
	http.Redirect(w, r, target, http.StatusSeeOther)
}
