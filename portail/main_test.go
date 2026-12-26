package main

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"net/url"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"github.com/coreos/go-oidc/v3/oidc/oidctest"
)

const testConfig = `
title: Test
account_url: https://idp.example/me
categories:
  - name: Tous
    apps:
      - {name: Écran, url: "https://public.example"}
      - {name: Mail}
  - name: Réservé
    role: admin
    apps:
      - {name: Switch, url: "https://switch.example"}
`

// fakeIdP simule Zitadel : autorisation immédiate, PKCE vérifié, id_token signé.
type fakeIdP struct {
	*httptest.Server
	roles     string // valeur JSON du claim de rôles
	nonce     string // si non vide, remplace le nonce attendu
	challenge string
	gotNonce  string
}

func newFakeIdP(t *testing.T) *fakeIdP {
	t.Helper()
	priv, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	keys := &oidctest.Server{PublicKeys: []oidctest.PublicKey{{PublicKey: priv.Public(), KeyID: "k", Algorithm: oidc.RS256}}}
	f := &fakeIdP{roles: "{}"}
	mux := http.NewServeMux()
	mux.Handle("/", keys)
	mux.HandleFunc("/.well-known/openid-configuration", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"issuer": f.URL, "authorization_endpoint": f.URL + "/authorize", "token_endpoint": f.URL + "/oauth/token",
			"jwks_uri": f.URL + "/keys", "end_session_endpoint": f.URL + "/end",
			"id_token_signing_alg_values_supported": []string{"RS256"},
		})
	})
	mux.HandleFunc("/authorize", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		f.challenge, f.gotNonce = q.Get("code_challenge"), q.Get("nonce")
		http.Redirect(w, r, q.Get("redirect_uri")+"?code=c&state="+url.QueryEscape(q.Get("state")), http.StatusFound)
	})
	mux.HandleFunc("/oauth/token", func(w http.ResponseWriter, r *http.Request) {
		sum := sha256.Sum256([]byte(r.FormValue("code_verifier")))
		if base64.RawURLEncoding.EncodeToString(sum[:]) != f.challenge {
			http.Error(w, "pkce", http.StatusBadRequest)
			return
		}
		nonce := f.gotNonce
		if f.nonce != "" {
			nonce = f.nonce
		}
		claims := fmt.Sprintf(`{"iss":%q,"aud":"portail","sub":"1","name":"Alice","nonce":%q,"exp":%d,%q:%s}`,
			f.URL, nonce, time.Now().Add(time.Hour).Unix(), rolesClaim, f.roles)
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"access_token": "a", "token_type": "Bearer", "id_token": oidctest.SignIDToken(priv, "k", oidc.RS256, claims),
		})
	})
	f.Server = httptest.NewServer(mux)
	t.Cleanup(f.Close)
	keys.SetIssuer(f.URL)
	return f
}

// newPortal démarre le portail en TLS (cookies Secure) et un navigateur simulé.
func newPortal(t *testing.T, issuer string) (string, *http.Client) {
	t.Helper()
	cfg, err := parseConfig([]byte(testConfig))
	if err != nil {
		t.Fatal(err)
	}
	jar, err := newCookieJar(strings.Repeat("k", 32))
	if err != nil {
		t.Fatal(err)
	}
	a := &auth{issuer: issuer, clientID: "portail", jar: jar, client: http.DefaultClient}
	srv := httptest.NewTLSServer((&server{cfg: cfg, auth: a}).handler())
	t.Cleanup(srv.Close)
	a.baseURL = srv.URL
	c := srv.Client()
	c.Jar, _ = cookiejar.New(nil)
	return srv.URL, c
}

func get(t *testing.T, c *http.Client, u string) (int, string) {
	t.Helper()
	res, err := c.Get(u)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	b, _ := io.ReadAll(res.Body)
	return res.StatusCode, string(b)
}

func TestLoginShowsAppsByRole(t *testing.T) {
	for _, tc := range []struct {
		name, roles string
		admin       bool
	}{
		{"sans rôle", `{}`, false},
		{"autre rôle", `{"famille":{"1":"ffd.link"}}`, false},
		{"admin", `{"admin":{"1":"ffd.link"}}`, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			idp := newFakeIdP(t)
			idp.roles = tc.roles
			base, c := newPortal(t, idp.URL)

			if _, body := get(t, c, base+"/"); strings.Contains(body, "public.example") || strings.Contains(body, "Mon compte") || !strings.Contains(body, `href="/login"`) {
				t.Fatalf("page anonyme inattendue :\n%s", body)
			}
			code, body := get(t, c, base+"/login")
			if code != http.StatusOK || !strings.Contains(body, "Alice") || !strings.Contains(body, "https://public.example") || !strings.Contains(body, `href="https://idp.example/me"`) {
				t.Fatalf("connexion : %d\n%s", code, body)
			}
			if got := strings.Contains(body, "switch.example"); got != tc.admin {
				t.Errorf("catégorie admin visible = %v, attendu %v", got, tc.admin)
			}
		})
	}
}

func TestLogout(t *testing.T) {
	idp := newFakeIdP(t)
	base, c := newPortal(t, idp.URL)
	get(t, c, base+"/login")

	// Un autre site ne peut pas déconnecter l'utilisateur.
	req, _ := http.NewRequest(http.MethodPost, base+"/logout", nil)
	req.Header.Set("Sec-Fetch-Site", "cross-site")
	res, err := c.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusForbidden {
		t.Fatalf("logout inter-site : %d", res.StatusCode)
	}

	c.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	res, err = c.Post(base+"/logout", "", nil)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if loc := res.Header.Get("Location"); !strings.HasPrefix(loc, idp.URL+"/end?") {
		t.Errorf("redirection : %q", loc)
	}
	if _, body := get(t, c, base+"/"); strings.Contains(body, "Alice") {
		t.Error("toujours connecté après déconnexion")
	}
}

func TestCallbackRejects(t *testing.T) {
	t.Run("sans login en cours", func(t *testing.T) {
		base, c := newPortal(t, newFakeIdP(t).URL)
		if code, _ := get(t, c, base+"/oidc/callback?code=c&state="); code != http.StatusBadRequest {
			t.Errorf("code %d", code)
		}
	})
	t.Run("mauvais nonce", func(t *testing.T) {
		idp := newFakeIdP(t)
		idp.nonce = "rejoué"
		base, c := newPortal(t, idp.URL)
		if code, _ := get(t, c, base+"/login"); code != http.StatusUnauthorized {
			t.Errorf("code %d", code)
		}
		if _, body := get(t, c, base+"/"); strings.Contains(body, "Alice") {
			t.Error("session ouverte malgré le refus")
		}
	})
}

func TestCookieJar(t *testing.T) {
	jar, _ := newCookieJar(strings.Repeat("k", 32))
	other, _ := newCookieJar(strings.Repeat("x", 32))
	issue := func(j *cookieJar, name string, ttl time.Duration) string {
		w := httptest.NewRecorder()
		if err := j.set(w, name, Session{Name: "Alice"}, ttl); err != nil {
			t.Fatal(err)
		}
		return w.Result().Cookies()[0].Value
	}
	valid := issue(jar, sessionCookie, time.Hour)
	for _, tc := range []struct {
		name, value string
		want        bool
	}{
		{"valide", valid, true},
		{"altéré", "AAAA" + valid[4:], false},
		{"expiré", issue(jar, sessionCookie, -time.Second), false},
		{"autre clé", issue(other, sessionCookie, time.Hour), false},
		{"cookie de login réutilisé", issue(jar, loginCookie, time.Hour), false},
	} {
		r := httptest.NewRequest(http.MethodGet, "/", nil)
		r.AddCookie(&http.Cookie{Name: sessionCookie, Value: tc.value})
		var s Session
		if got := jar.get(r, sessionCookie, &s); got != tc.want {
			t.Errorf("%s : %v, attendu %v", tc.name, got, tc.want)
		}
	}
	if _, err := newCookieJar("courte"); err == nil {
		t.Error("clé trop courte acceptée")
	}
}

func TestConfig(t *testing.T) {
	// La configuration déployée doit être valide.
	raw, err := os.ReadFile("../dev/portail/apps.yaml")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := parseConfig(raw); err != nil {
		t.Errorf("apps.yaml : %v", err)
	}
	for _, bad := range []string{
		"account_url: 'javascript:alert(1)'",
		"categories: [{name: A, apps: [{name: x, url: 'javascript:alert(1)'}]}]",
		"categories: [{name: A, apps: [{name: x, icon: inexistante}]}]",
		"categories: [{name: A, roles: admin}]",
		"categories: [{name: A, apps: [{url: 'https://x.example'}]}]",
	} {
		if _, err := parseConfig([]byte(bad)); err == nil {
			t.Errorf("accepté à tort : %s", bad)
		}
	}
}
