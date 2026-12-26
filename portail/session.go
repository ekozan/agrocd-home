package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"time"
)

// Le préfixe __Host- impose Secure, Path=/ et l'absence de Domain : aucun autre
// sous-domaine ne peut poser ni lire ces cookies.
const (
	sessionCookie = "__Host-portail_session"
	loginCookie   = "__Host-portail_login"
)

// Session est l'identité conservée après connexion, sans état côté serveur.
type Session struct {
	Name  string   `json:"n"`
	Roles []string `json:"r,omitempty"`
}

// loginState vit le temps de l'aller-retour vers Zitadel.
type loginState struct {
	State    string `json:"s"`
	Nonce    string `json:"n"`
	Verifier string `json:"v"`
}

type envelope struct {
	Exp  int64           `json:"e"`
	Data json.RawMessage `json:"d"`
}

// cookieJar chiffre et authentifie les cookies (AES-256-GCM).
type cookieJar struct{ aead cipher.AEAD }

func newCookieJar(secret string) (*cookieJar, error) {
	if len(secret) < 32 {
		return nil, errors.New("la clé de session doit faire au moins 32 caractères")
	}
	key := sha256.Sum256([]byte(secret))
	block, err := aes.NewCipher(key[:])
	if err != nil {
		return nil, err
	}
	aead, err := cipher.NewGCMWithRandomNonce(block)
	if err != nil {
		return nil, err
	}
	return &cookieJar{aead}, nil
}

func (j *cookieJar) set(w http.ResponseWriter, name string, v any, ttl time.Duration) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	raw, err := json.Marshal(envelope{Exp: time.Now().Add(ttl).Unix(), Data: data})
	if err != nil {
		return err
	}
	// Le nom est authentifié : un cookie de login ne passe pas pour une session.
	sealed := j.aead.Seal(nil, nil, raw, []byte(name))
	http.SetCookie(w, newCookie(name, base64.RawURLEncoding.EncodeToString(sealed), int(ttl.Seconds())))
	return nil
}

func (j *cookieJar) get(r *http.Request, name string, v any) bool {
	c, err := r.Cookie(name)
	if err != nil {
		return false
	}
	sealed, err := base64.RawURLEncoding.DecodeString(c.Value)
	if err != nil {
		return false
	}
	raw, err := j.aead.Open(nil, nil, sealed, []byte(name))
	if err != nil {
		return false
	}
	var e envelope
	if json.Unmarshal(raw, &e) != nil || time.Now().Unix() >= e.Exp {
		return false
	}
	return json.Unmarshal(e.Data, v) == nil
}

func clearCookie(w http.ResponseWriter, name string) {
	http.SetCookie(w, newCookie(name, "", -1))
}

func newCookie(name, value string, maxAge int) *http.Cookie {
	return &http.Cookie{
		Name: name, Value: value, Path: "/", MaxAge: maxAge,
		Secure: true, HttpOnly: true, SameSite: http.SameSiteLaxMode,
	}
}
