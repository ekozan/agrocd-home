// Portail : page d'accueil des services du homelab, derrière un login Zitadel.
package main

import (
	"bytes"
	"cmp"
	"context"
	"embed"
	"errors"
	"flag"
	"fmt"
	"html/template"
	"io/fs"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"path"
	"strings"
	"syscall"
	"time"
)

//go:embed web
var web embed.FS

var (
	icons = loadIcons()
	page  = template.Must(template.New("index.html").Funcs(template.FuncMap{
		"icon":    func(name string) template.HTML { return icons[name] },
		"initial": func(name string) string { return string([]rune(name)[:1]) },
	}).ParseFS(web, "web/index.html"))
)

// loadIcons lit les SVG embarqués ; ils sont insérés tels quels dans la page
// pour suivre la couleur du texte (thème clair / sombre).
func loadIcons() map[string]template.HTML {
	files, err := fs.Glob(web, "web/icons/*.svg")
	if err != nil {
		panic(err)
	}
	m := make(map[string]template.HTML, len(files))
	for _, f := range files {
		raw, err := web.ReadFile(f)
		if err != nil {
			panic(err)
		}
		m[strings.TrimSuffix(path.Base(f), ".svg")] = template.HTML(raw)
	}
	return m
}

type server struct {
	cfg  *Config
	auth *auth
	dev  *Session // mode -dev : utilisateur fictif, pas de Zitadel
}

func (s *server) session(r *http.Request) *Session {
	if s.dev != nil {
		return s.dev
	}
	var sess Session
	if !s.auth.jar.get(r, sessionCookie, &sess) {
		return nil
	}
	return &sess
}

func (s *server) index(w http.ResponseWriter, r *http.Request) {
	data := struct {
		Title      string
		AccountURL string
		User       *Session
		Categories []Category
	}{Title: s.cfg.Title, AccountURL: s.cfg.AccountURL, User: s.session(r)}
	if data.User != nil {
		data.Categories = s.cfg.visibleTo(data.User.Roles)
	}
	var buf bytes.Buffer
	if err := page.Execute(&buf, data); err != nil {
		slog.Error("rendu", "err", err)
		http.Error(w, "Erreur interne.", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	_, _ = buf.WriteTo(w)
}

func (s *server) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", s.index)
	mux.HandleFunc("GET /style.css", func(w http.ResponseWriter, r *http.Request) {
		http.ServeFileFS(w, r, web, "web/style.css")
	})
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte("ok\n"))
	})
	formAction := "'self'"
	if s.dev == nil {
		mux.HandleFunc("GET /login", s.auth.login)
		mux.HandleFunc("GET /oidc/callback", s.auth.callback)
		mux.HandleFunc("POST /logout", s.auth.logout)
		// La déconnexion redirige vers Zitadel, et form-action couvre aussi les
		// redirections qui suivent l'envoi d'un formulaire.
		if u, err := url.Parse(s.auth.issuer); err == nil {
			formAction += " " + u.Scheme + "://" + u.Host
		}
	}
	csp := "default-src 'none'; style-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action " + formAction
	next := http.NewCrossOriginProtection().Handler(mux)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("Content-Security-Policy", csp)
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("Referrer-Policy", "no-referrer")
		next.ServeHTTP(w, r)
	})
}

func run() error {
	dev := flag.Bool("dev", false, "aperçu local sans Zitadel (écoute sur 127.0.0.1 uniquement)")
	devRoles := flag.String("dev-roles", "admin", "rôles de l'utilisateur fictif, séparés par des virgules")
	flag.Parse()

	cfg, err := loadConfig(cmp.Or(os.Getenv("PORTAIL_CONFIG"), "/etc/portail/apps.yaml"))
	if err != nil {
		return fmt.Errorf("configuration : %w", err)
	}
	s := &server{cfg: cfg}
	addr := ":8080"
	if *dev {
		addr = "127.0.0.1:8080"
		s.dev = &Session{Name: "Aperçu local", Roles: strings.Split(*devRoles, ",")}
	} else {
		env := map[string]string{}
		for _, k := range []string{"PORTAIL_BASE_URL", "PORTAIL_OIDC_ISSUER", "PORTAIL_OIDC_CLIENT_ID", "PORTAIL_SESSION_KEY"} {
			if env[k] = os.Getenv(k); env[k] == "" {
				return fmt.Errorf("variable %s manquante", k)
			}
		}
		jar, err := newCookieJar(env["PORTAIL_SESSION_KEY"])
		if err != nil {
			return err
		}
		s.auth = &auth{
			issuer:   env["PORTAIL_OIDC_ISSUER"],
			clientID: env["PORTAIL_OIDC_CLIENT_ID"],
			baseURL:  strings.TrimRight(env["PORTAIL_BASE_URL"], "/"),
			jar:      jar,
			client:   &http.Client{Timeout: 10 * time.Second},
		}
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	srv := &http.Server{Addr: addr, Handler: s.handler(), ReadHeaderTimeout: 5 * time.Second}
	done := make(chan error, 1)
	go func() {
		<-ctx.Done()
		c, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		done <- srv.Shutdown(c)
	}()
	slog.Info("portail démarré", "addr", addr, "dev", *dev)
	if err := srv.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return <-done
}

func main() {
	if err := run(); err != nil {
		slog.Error("arrêt", "err", err)
		os.Exit(1)
	}
}
