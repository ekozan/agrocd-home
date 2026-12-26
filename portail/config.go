package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"slices"

	"go.yaml.in/yaml/v3"
)

// Config est le contenu de apps.yaml.
type Config struct {
	Title      string     `yaml:"title"`
	Categories []Category `yaml:"categories"`
}

// Category regroupe des apps. Role vide : visible par tout compte connecté ;
// sinon, seulement par les comptes qui ont ce rôle dans le projet Zitadel.
type Category struct {
	Name string `yaml:"name"`
	Role string `yaml:"role"`
	Apps []App  `yaml:"apps"`
}

// App est un lien. URL vide : affichée grisée, « à configurer ».
type App struct {
	Name        string `yaml:"name"`
	Description string `yaml:"description"`
	URL         string `yaml:"url"`
	Icon        string `yaml:"icon"` // nom d'un fichier de web/icons, sans .svg
}

func loadConfig(path string) (*Config, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return parseConfig(raw)
}

func parseConfig(raw []byte) (*Config, error) {
	var c Config
	dec := yaml.NewDecoder(bytes.NewReader(raw))
	dec.KnownFields(true) // une faute de frappe dans une clé doit se voir
	if err := dec.Decode(&c); err != nil && !errors.Is(err, io.EOF) {
		return nil, err
	}
	if c.Title == "" {
		c.Title = "Portail"
	}
	for _, cat := range c.Categories {
		if cat.Name == "" {
			return nil, errors.New("catégorie sans nom")
		}
		for _, a := range cat.Apps {
			if a.Name == "" {
				return nil, fmt.Errorf("catégorie %q : app sans nom", cat.Name)
			}
			if a.URL != "" {
				u, err := url.Parse(a.URL)
				if err != nil || u.Host == "" || (u.Scheme != "https" && u.Scheme != "http") {
					return nil, fmt.Errorf("app %q : URL http(s) invalide : %q", a.Name, a.URL)
				}
			}
			if a.Icon != "" && icons[a.Icon] == "" {
				return nil, fmt.Errorf("app %q : icône inconnue : %q", a.Name, a.Icon)
			}
		}
	}
	return &c, nil
}

// visibleTo renvoie les catégories que ces rôles permettent d'afficher.
func (c *Config) visibleTo(roles []string) []Category {
	var out []Category
	for _, cat := range c.Categories {
		if cat.Role == "" || slices.Contains(roles, cat.Role) {
			out = append(out, cat)
		}
	}
	return out
}
