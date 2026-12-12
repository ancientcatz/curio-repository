// Package main renders a Curio repository index as a single HTML document.
//
// The generator downloads a pacman repository database from R2,
// parses it to extract the package list, runs nvchecker to detect
// upstream updates, and renders the complete page with type-safe HTML
// using elem-go.
//
// Usage:
//   curio-index -repo <repo-name> -arch <arch> -r2-url <url>
//
// The repo name determines the branding (Curio vs Curio Alpha) and
// the accent color.
package main

import (
        "archive/tar"
        "compress/gzip"
        "encoding/json"
        "flag"
        "fmt"
        "io"
        "log"
        "net/http"
        "os"
        "os/exec"
        "path/filepath"
        "regexp"
        "sort"
        "strings"

        "github.com/chasefleming/elem-go"
        "github.com/chasefleming/elem-go/attrs"
        "github.com/chasefleming/elem-go/styles"
)

// --- Data types -----------------------------------------------------

type Package struct {
        Group       string
        Name        string
        Version     string
        Description string
        Status      string // "ok", "update", "rolling", or "none"
        Available   string // Optional update badge text, e.g. "3.3.6 available".
}

type TextSpan struct {
        Text string
        Bold bool
}

type SetupStep struct {
        Label   string
        Command string
}

type Config struct {
        Lang        string
        Title       string
        Subtitle    string
        Setup       []SetupStep
        SetupNote   []TextSpan
        SourceLabel string
        SourceURL   string
        AccentLight string
        AccentDark  string
}

type RenderFunc func(packages []Package) string

// --- Pacman DB parsing ----------------------------------------------

type descEntry struct {
        Name        string
        Version     string
        Description string
        URL         string
}

// parsePacmanDB downloads and parses a pacman repository database
// (.tar.gz containing directories with desc files).
func parsePacmanDB(dbURL string) ([]descEntry, error) {
        resp, err := http.Get(dbURL)
        if err != nil {
                return nil, fmt.Errorf("fetching %s: %w", dbURL, err)
        }
        defer resp.Body.Close()

        if resp.StatusCode != 200 {
                return nil, fmt.Errorf("HTTP %d for %s", resp.StatusCode, dbURL)
        }

        gz, err := gzip.NewReader(resp.Body)
        if err != nil {
                return nil, fmt.Errorf("gunzip: %w", err)
        }
        defer gz.Close()

        tr := tar.NewReader(gz)
        var entries []descEntry

        for {
                hdr, err := tr.Next()
                if err == io.EOF {
                        break
                }
                if err != nil {
                        return nil, fmt.Errorf("tar read: %w", err)
                }

                if !strings.HasSuffix(hdr.Name, "/desc") {
                        continue
                }

                body, err := io.ReadAll(tr)
                if err != nil {
                        continue
                }

                entry := parseDesc(string(body))
                if entry.Name != "" {
                        entries = append(entries, entry)
                }
        }

        sort.Slice(entries, func(i, j int) bool {
                return entries[i].Name < entries[j].Name
        })

        return entries, nil
}

// parseDesc parses a pacman desc file. The format is key-value
// pairs with %KEY% headers followed by value lines.
func parseDesc(content string) descEntry {
        var entry descEntry
        lines := strings.Split(content, "\n")
        var currentKey string
        for _, line := range lines {
                line = strings.TrimSpace(line)
                if line == "" {
                        currentKey = ""
                        continue
                }
                if strings.HasPrefix(line, "%") && strings.HasSuffix(line, "%") {
                        currentKey = strings.ToUpper(strings.Trim(line, "%"))
                        continue
                }
                switch currentKey {
                case "NAME":
                        if entry.Name == "" {
                                entry.Name = line
                        }
                case "VERSION":
                        if entry.Version == "" {
                                entry.Version = line
                        }
                case "DESC":
                        if entry.Description == "" {
                                entry.Description = line
                        }
                case "URL":
                        if entry.URL == "" {
                                entry.URL = line
                        }
                }
        }
        return entry
}

// --- nvchecker integration ------------------------------------------

type nvcheckerResult map[string]string // pkgname -> upstream version

// runNvchecker runs nvchecker for all packages in pkgsDir that have
// a .nvchecker.toml file. Returns a map of package name to upstream
// version.
func runNvchecker(pkgsDir string) nvcheckerResult {
        result := make(nvcheckerResult)

        entries, err := os.ReadDir(pkgsDir)
        if err != nil {
                log.Printf("nvchecker: cannot read %s: %v", pkgsDir, err)
                return result
        }

        // Collect all .nvchecker.toml files into a combined config.
        var combinedConfig strings.Builder
        pkgNames := make(map[string]string) // section name -> package dir name

        for _, entry := range entries {
                if !entry.IsDir() {
                        continue
                }
                nvFile := filepath.Join(pkgsDir, entry.Name(), ".nvchecker.toml")
                if _, err := os.Stat(nvFile); err != nil {
                        continue
                }
                data, err := os.ReadFile(nvFile)
                if err != nil {
                        continue
                }
                combinedConfig.Write(data)
                combinedConfig.WriteString("\n")

                // Extract the section name from the TOML (first [bracket] line).
                for _, line := range strings.Split(string(data), "\n") {
                        line = strings.TrimSpace(line)
                        if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
                                sectionName := strings.Trim(line, "[]")
                                pkgNames[sectionName] = entry.Name()
                                break
                        }
                }
        }

        if len(pkgNames) == 0 {
                return result
        }

        // Write the combined config to a temp file.
        tmpFile, err := os.CreateTemp("", "curio-nvchecker-*.toml")
        if err != nil {
                return result
        }
        defer os.Remove(tmpFile.Name())
        tmpFile.WriteString(combinedConfig.String())
        tmpFile.Close()

        // Run nvchecker.
        cmd := exec.Command("nvchecker", "-c", tmpFile.Name(), "-j", "-l", "error")
        cmd.Stderr = os.Stderr
        output, err := cmd.Output()
        if err != nil {
                log.Printf("nvchecker: command failed: %v", err)
                return result
        }

        // Parse JSON output (one JSON object per line).
        for _, line := range strings.Split(string(output), "\n") {
                line = strings.TrimSpace(line)
                if line == "" {
                        continue
                }
                var obj map[string]interface{}
                if err := json.Unmarshal([]byte(line), &obj); err != nil {
                        continue
                }
                for section, val := range obj {
                        if m, ok := val.(map[string]interface{}); ok {
                                if ver, ok := m["version"].(string); ok {
                                        if pkgDir, exists := pkgNames[section]; exists {
                                                result[pkgDir] = ver
                                        }
                                }
                        }
                }
        }

        return result
}

// compareVersions compares a pacman version (e.g. "2.47-1") with an
// upstream version (e.g. "2.47"). Returns true if the upstream is newer.
func upstreamIsNewer(current, upstream string) bool {
        // Strip pkgrel (everything after the last "-").
        baseVer := current
        if idx := strings.LastIndex(baseVer, "-"); idx > 0 {
                baseVer = baseVer[:idx]
        }

        // Simple comparison: if they differ, upstream may be newer.
        // A real implementation would use vercmp.
        return baseVer != upstream && upstream != ""
}

// --- Config and branding --------------------------------------------

func configForRepo(repoName string, installURL string) Config {
        switch repoName {
        case "curio":
                return Config{
                        Title:       "Curio Repository",
                        Subtitle:    "A custom Termux pacman repository.",
                        AccentLight: "#92b6f0",
                        AccentDark:  "#a0bff0",
                        Setup: []SetupStep{
                                {Label: "Install the keyring and repository", Command: "curl -fsSL " + installURL + " | sh"},
                                {Label: "Install a package", Command: "pacman -S <package-name>"},
                        },
                        SetupNote: []TextSpan{
                                {Text: "The script adds the repository and installs the GPG key automatically. Press "},
                                {Text: "Y", Bold: true},
                                {Text: " when prompted."},
                        },
                        SourceLabel: "github.com/ancientcatz/curio-repository",
                        SourceURL:   "https://github.com/ancientcatz/curio-repository",
                }
        case "curio-alpha":
                return Config{
                        Title:       "Curio Alpha Repository",
                        Subtitle:    "A staging Termux pacman repository for Curio.",
                        AccentLight: "#ff5858",
                        AccentDark:  "#ff7777",
                        Setup: []SetupStep{
                                {Label: "Install the keyring and repository", Command: "curl -fsSL " + installURL + " | sh"},
                                {Label: "Install a package", Command: "pacman -S <package-name>"},
                        },
                        SetupNote: []TextSpan{
                                {Text: "The script adds the repository and installs the GPG key automatically. Press "},
                                {Text: "Y", Bold: true},
                                {Text: " when prompted."},
                        },
                        SourceLabel: "github.com/ancientcatz/curio-repository",
                        SourceURL:   "https://github.com/ancientcatz/curio-repository",
                }
        default:
                return Config{
                        Title:       repoName,
                        Subtitle:    "",
                        AccentLight: "#0969da",
                        AccentDark:  "#4493f8",
                }
        }
}

// --- CSS ------------------------------------------------------------

type cssRule struct {
        selector string
        props    styles.Props
        pseudo   map[string]styles.Props
        media    map[string]styles.Props
}

func buildCSSRules(cfg Config) []cssRule {
        return []cssRule{
                {selector: ":root", props: styles.Props{
                        "--bg": "#ffffff", "--fg": "#1f2328", "--muted": "#59636e",
                        "--border": "#d1d9e0", "--surface": "#f6f8fa", "--surface-2": "#eef1f4",
                        "--accent": cfg.AccentLight,
                        "--upd-fg": "#9a6700", "--upd-bg": "#fff8c5", "--upd-bd": "#eac54f",
                        "--neu-fg": "#59636e", "--neu-bd": "#d1d9e0",
                        "--mono": `ui-monospace, "SFMono-Regular", "SF Mono", Menlo,
          Consolas, monospace`,
                }},
                {selector: ":root", media: map[string]styles.Props{
                        "@media (prefers-color-scheme: dark)": {
                                "--bg": "#0d1117", "--fg": "#e6edf3", "--muted": "#9198a1",
                                "--border": "#2a313c", "--surface": "#161b22", "--surface-2": "#1c2128",
                                "--accent": cfg.AccentDark,
                                "--upd-fg": "#d29922", "--upd-bg": "#34280f", "--upd-bd": "#bb800966",
                                "--neu-fg": "#9198a1", "--neu-bd": "#2a313c",
                        },
                }},
                {selector: "*", props: styles.Props{styles.Margin: "0", styles.Padding: "0", styles.BoxSizing: "border-box"}},
                {selector: "body", props: styles.Props{
                        styles.FontFamily: `-apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica,
          Arial, sans-serif`,
                        styles.LineHeight: "1.55", styles.Color: "var(--fg)", styles.Background: "var(--bg)",
                }},
                {selector: ".container", props: styles.Props{styles.MaxWidth: "900px", styles.Margin: "0 auto", styles.Padding: "2.5rem 1.25rem 4rem"}},
                {selector: "h1", props: styles.Props{styles.FontSize: "1.5rem", styles.FontWeight: "600"}},
                {selector: ".subtitle", props: styles.Props{styles.Color: "var(--muted)", styles.FontSize: "0.92rem", styles.Margin: "0.2rem 0 2rem"}},
                {selector: "h2", props: styles.Props{styles.FontSize: "0.72rem", styles.FontWeight: "600", styles.TextTransform: "uppercase", styles.LetterSpacing: "0.06em", styles.Color: "var(--muted)"}},
                {selector: ".section", props: styles.Props{styles.MarginBottom: "2rem"}},
                {selector: ".cmd-label", props: styles.Props{styles.Display: "block", styles.FontSize: "0.82rem", styles.Color: "var(--muted)", styles.Margin: "0.7rem 0 0.2rem"}},
                {selector: ".cmd-wrap", props: styles.Props{styles.Position: "relative", styles.Display: "flex", styles.AlignItems: "stretch"}},
                {selector: ".cmd", props: styles.Props{styles.Flex: "1", styles.MinWidth: "0", styles.FontFamily: "var(--mono)", styles.FontSize: "0.83rem", styles.Background: "var(--surface)", styles.Border: "1px solid var(--border)", styles.BorderRadius: "6px 0 0 6px", styles.BorderRight: "none", styles.Padding: "0.55rem 0.7rem", styles.OverflowX: "auto", styles.WhiteSpace: "pre"}},
                {selector: ".chip", props: styles.Props{styles.FontFamily: "inherit", styles.Color: "var(--muted)", styles.Background: "var(--surface)", styles.Border: "1px solid var(--border)", styles.Cursor: "pointer"}},
                {selector: ".copy", props: styles.Props{styles.FontFamily: "inherit", styles.Color: "var(--muted)", styles.Background: "var(--surface)", styles.Border: "1px solid var(--border)", styles.Cursor: "pointer"}},
                {selector: ".copy", props: styles.Props{styles.Display: "flex", styles.AlignItems: "flex-start", styles.JustifyContent: "center", styles.FontSize: "0.83rem", styles.LineHeight: "1.55", styles.BorderRadius: "0 6px 6px 0", styles.Padding: "0.55rem 0.7rem", styles.WhiteSpace: "nowrap"}},
                {selector: ".copy", pseudo: map[string]styles.Props{":hover": {styles.Background: "var(--surface-2)", styles.Color: "var(--fg)"}}},
                {selector: ".note", props: styles.Props{styles.FontSize: "0.82rem", styles.Color: "var(--muted)", styles.MarginTop: "0.7rem"}},
                {selector: "a", props: styles.Props{styles.Color: "var(--accent)", styles.TextDecoration: "none"}},
                {selector: "a", pseudo: map[string]styles.Props{":hover": {styles.TextDecoration: "underline"}}},
                {selector: ".source", props: styles.Props{styles.FontSize: "0.86rem", styles.Color: "var(--muted)"}},
                {selector: ".pkg-head", props: styles.Props{styles.Display: "flex", styles.AlignItems: "baseline", styles.JustifyContent: "space-between", styles.Gap: "1rem", styles.MarginBottom: "0.6rem"}},
                {selector: ".summary", props: styles.Props{styles.FontSize: "0.82rem", styles.Color: "var(--muted)"}},
                {selector: ".summary b", props: styles.Props{styles.Color: "var(--upd-fg)", styles.FontWeight: "600"}},
                {selector: ".controls", props: styles.Props{styles.Display: "flex", styles.FlexWrap: "wrap", styles.AlignItems: "center", styles.Gap: "0.5rem", styles.MarginBottom: "0.8rem"}},
                {selector: ".chips.hidden", props: styles.Props{styles.Display: "none"}},
                {selector: "#search", props: styles.Props{styles.Flex: "1", styles.MinWidth: "180px", styles.FontFamily: "var(--mono)", styles.FontSize: "0.85rem", styles.Padding: "0.5rem 0.7rem", styles.Border: "1px solid var(--border)", styles.BorderRadius: "6px", styles.Background: "var(--surface)", styles.Color: "inherit", styles.Outline: "none"}},
                {selector: "#search", pseudo: map[string]styles.Props{":focus": {styles.BorderColor: "var(--accent)"}}},
                {selector: ".chips", props: styles.Props{styles.Display: "flex", styles.Gap: "0.4rem"}},
                {selector: ".chip", props: styles.Props{styles.Display: "inline-flex", styles.AlignItems: "center", styles.FontSize: "0.82rem", styles.BorderRadius: "6px", styles.Padding: "0.4rem 0.75rem"}},
                {selector: ".chip", pseudo: map[string]styles.Props{":hover": {styles.Color: "var(--fg)"}}},
                {selector: ".chip.active", props: styles.Props{styles.Color: "var(--fg)", styles.BorderColor: "var(--accent)", styles.Background: "var(--surface-2)"}},
                {selector: ".chip .n", props: styles.Props{styles.Color: "var(--muted)"}},
                {selector: "#pkglist", props: styles.Props{styles.BorderRadius: "8px", styles.Overflow: "hidden", styles.BoxShadow: "0 0 0 1px var(--border)"}},
                {selector: ".pkg", props: styles.Props{styles.Display: "flex", styles.AlignItems: "center", styles.Gap: "0.75rem", styles.Padding: "0.6rem 0.85rem", styles.BorderTop: "1px solid var(--border)"}},
                {selector: ".pkg", pseudo: map[string]styles.Props{":hover": {styles.Background: "var(--surface)"}}},
                {selector: ".pkg.hidden", props: styles.Props{styles.Display: "none"}},
                {selector: ".pkg-info", props: styles.Props{styles.Flex: "1", styles.MinWidth: "0"}},
                {selector: ".pkg-row", props: styles.Props{styles.Display: "flex", styles.AlignItems: "center", styles.Gap: "0.5rem"}},
                {selector: ".name", props: styles.Props{styles.FontWeight: "600", styles.FontSize: "0.95rem", styles.MinWidth: "0", styles.Overflow: "hidden", styles.TextOverflow: "ellipsis", styles.WhiteSpace: "nowrap"}},
                {selector: ".ver", props: styles.Props{styles.FontFamily: "var(--mono)", styles.FontSize: "0.8rem", styles.Color: "var(--muted)", styles.FlexShrink: "0"}},
                {selector: ".dl", props: styles.Props{styles.FontFamily: "var(--mono)", styles.FontSize: "0.78rem", styles.Color: "var(--muted)", styles.FlexShrink: "0"}},
                {selector: ".dl", pseudo: map[string]styles.Props{":empty": {styles.Display: "none"}}},
                {selector: ".dl", pseudo: map[string]styles.Props{":not(:empty)": {styles.Border: "1px solid var(--border)", styles.BorderRadius: "5px", styles.Padding: "0.05rem 0.35rem"}}},
                {selector: ".desc", props: styles.Props{styles.FontSize: "0.85rem", styles.Color: "var(--muted)", styles.MarginTop: "0.15rem"}},
                {selector: ".badge", props: styles.Props{styles.FontSize: "0.72rem", styles.FontWeight: "500", styles.LineHeight: "1.4", styles.Padding: "0.1rem 0.5rem", styles.BorderRadius: "999px", styles.Border: "1px solid var(--neu-bd)", styles.Color: "var(--neu-fg)", styles.WhiteSpace: "nowrap", styles.FlexShrink: "0"}},
                {selector: ".badge.update", props: styles.Props{styles.Color: "var(--upd-fg)", styles.Background: "var(--upd-bg)", styles.BorderColor: "var(--upd-bd)"}},
                {selector: ".empty", props: styles.Props{styles.Padding: "1.5rem", styles.TextAlign: "center", styles.Color: "var(--muted)", styles.FontSize: "0.88rem"}},
        }
}

const script = `(function() {
        var list = document.getElementById("pkglist");
        var pkgs = [].slice.call(list.querySelectorAll(".pkg"));
        var search = document.getElementById("search");
        var chips = [].slice.call(document.querySelectorAll(".chip"));
        var filter = "all";
        var updates = pkgs.filter(function(p) {
          return p.getAttribute("data-status") === "update";
        }).length;
        document.getElementById("summary").textContent = pkgs.length + " packages";
        if (updates) {
          document.getElementById("upd-n").textContent = "(" + updates + ")";
        } else {
          document.querySelector(".chips").classList.add("hidden");
        }

        function apply() {
          var q = search.value.toLowerCase();
          var shown = 0;
          pkgs.forEach(function(p) {
            var okFilter = filter === "all" || p.getAttribute("data-status") === filter;
            var okSearch = !q || p.textContent.toLowerCase().indexOf(q) !== -1;
            var vis = okFilter && okSearch;
            p.classList.toggle("hidden", !vis);
          });
        }

        search.addEventListener("input", apply);
        chips.forEach(function(c) {
          c.addEventListener("click", function() {
            chips.forEach(function(x) { x.classList.remove("active"); });
            c.classList.add("active");
            filter = c.getAttribute("data-filter");
            apply();
          });
        });

        // Copy buttons
        document.querySelectorAll(".copy").forEach(function(btn) {
          btn.addEventListener("click", function() {
            var text = btn.previousElementSibling.textContent;
            navigator.clipboard.writeText(text).then(function() {
              btn.textContent = "copied";
              setTimeout(function() { btn.textContent = "copy"; }, 1200);
            });
          });
        });
      })();`

// --- Rendering ------------------------------------------------------

func text(value string) elem.Node {
        return elem.Text(value)
}

func NewRenderer(cfg Config) RenderFunc {
        css := typeSafeCSS(buildCSSRules(cfg))
        return func(packages []Package) string {
                rendered := page(cfg, packages).Render()
                rendered = injectStyleTag(rendered, css)
                return prettyHTML(rendered)
        }
}

func packageList(pkgs []Package) elem.Node {
        const (
                dataPackage = attrs.DataPrefix + "package"
                dataStatus  = attrs.DataPrefix + "status"
        )

        nodes := make([]elem.Node, 0, len(pkgs))

        for _, pkg := range pkgs {
                info := elem.Div(attrs.Props{attrs.Class: "pkg-info"},
                        elem.Div(attrs.Props{attrs.Class: "pkg-row"},
                                elem.Span(attrs.Props{attrs.Class: "name"}, text(pkg.Name)),
                                elem.Span(attrs.Props{attrs.Class: "ver"}, text(pkg.Version)),
                        ),
                        elem.Div(attrs.Props{attrs.Class: "desc"}, text(pkg.Description)),
                )

                children := []elem.Node{info}

                switch pkg.Status {
                case "update":
                        if pkg.Available != "" {
                                children = append(children, elem.Span(attrs.Props{attrs.Class: "badge update"}, text(pkg.Available)))
                        }
                case "rolling":
                        children = append(children, elem.Span(attrs.Props{attrs.Class: "badge neutral"}, text("rolling")))
                }

                nodes = append(nodes, elem.Div(attrs.Props{
                        attrs.Class:    "pkg",
                        dataPackage:    pkg.Name,
                        dataStatus:     pkg.Status,
                }, children...))
        }

        return elem.Div(attrs.Props{attrs.ID: "pkglist"}, nodes...)
}

func updateCount(pkgs []Package) int {
        count := 0
        for _, pkg := range pkgs {
                if pkg.Status == "update" {
                        count++
                }
        }
        return count
}

func setupSection(cfg Config) elem.Node {
        children := []elem.Node{elem.H2(nil, text("Setup"))}
        for _, step := range cfg.Setup {
                children = append(children,
                        elem.Span(attrs.Props{attrs.Class: "cmd-label"}, text(step.Label)),
                        command(step.Command),
                )
        }
        if len(cfg.SetupNote) > 0 {
                spans := make([]elem.Node, 0, len(cfg.SetupNote))
                for _, span := range cfg.SetupNote {
                        if span.Bold {
                                spans = append(spans, elem.B(nil, text(span.Text)))
                        } else {
                                spans = append(spans, text(span.Text))
                        }
                }
                children = append(children, elem.P(attrs.Props{attrs.Class: "note"}, spans...))
        }
        return elem.Div(attrs.Props{attrs.Class: "section"}, children...)
}

func command(value string) elem.Node {
        return elem.Div(attrs.Props{attrs.Class: "cmd-wrap"},
                elem.Code(attrs.Props{attrs.Class: "cmd"}, text(value)),
                elem.Button(attrs.Props{attrs.Class: "copy", attrs.Type: "button"}, text("copy")),
        )
}

func page(cfg Config, pkgs []Package) elem.Node {
        lang := cfg.Lang
        if lang == "" {
                lang = "en"
        }

        updates := updateCount(pkgs)
        chipsClass := "chips"
        updateLabel := ""
        if updates == 0 {
                chipsClass += " hidden"
        } else {
                updateLabel = fmt.Sprintf("(%d)", updates)
        }

        chips := elem.Div(attrs.Props{attrs.Class: chipsClass},
                elem.Button(attrs.Props{
                        attrs.Class:   "chip active",
                        "data-filter": "all",
                        attrs.Type:    "button",
                }, text("All")),
                elem.Button(attrs.Props{
                        attrs.Class:   "chip",
                        "data-filter": "update",
                        attrs.Type:    "button",
                },
                        text("Updates "),
                        elem.Span(attrs.Props{attrs.Class: "n", attrs.ID: "upd-n"}, text(updateLabel)),
                ),
        )

        head := elem.Head(nil,
                elem.Meta(attrs.Props{attrs.Charset: "utf-8"}),
                elem.Meta(attrs.Props{attrs.Name: "viewport", attrs.Content: "width=device-width, initial-scale=1"}),
                elem.Title(nil, text(cfg.Title)),
        )

        packageSection := elem.Div(attrs.Props{attrs.Class: "section"},
                elem.Div(attrs.Props{attrs.Class: "pkg-head"},
                        elem.H2(nil, text("Packages")),
                        elem.Span(attrs.Props{attrs.Class: "summary", attrs.ID: "summary"}, text(fmt.Sprintf("%d packages", len(pkgs)))),
                ),
                elem.Div(attrs.Props{attrs.Class: "controls"},
                        elem.Input(attrs.Props{
                                attrs.Type:         "text",
                                attrs.ID:           "search",
                                attrs.Placeholder:  "search packages…",
                                attrs.Autocomplete: "off",
                        }),
                        chips,
                ),
                packageList(pkgs),
        )

        container := []elem.Node{elem.H1(nil, text(cfg.Title))}
        if cfg.Subtitle != "" {
                container = append(container, elem.P(attrs.Props{attrs.Class: "subtitle"}, text(cfg.Subtitle)))
        }
        if len(cfg.Setup) > 0 || len(cfg.SetupNote) > 0 {
                container = append(container, setupSection(cfg))
        }
        if cfg.SourceURL != "" {
                label := cfg.SourceLabel
                if label == "" {
                        label = cfg.SourceURL
                }
                container = append(container, elem.Div(attrs.Props{attrs.Class: "section source"},
                        text("Source: "),
                        elem.A(attrs.Props{attrs.Href: cfg.SourceURL}, text(label)),
                ))
        }
        container = append(container, packageSection)

        body := elem.Body(nil,
                elem.Div(attrs.Props{attrs.Class: "container"}, container...),
                elem.Script(nil, elem.Raw(script)),
        )

        return elem.Html(attrs.Props{attrs.Lang: lang}, head, body)
}

// --- CSS generation -------------------------------------------------

func typeSafeCSS(rules []cssRule) string {
        var sb strings.Builder
        for _, r := range rules {
                sb.WriteString(r.selector)
                sb.WriteString(" { ")
                for k, v := range r.props {
                        sb.WriteString(k)
                        sb.WriteString(": ")
                        sb.WriteString(fmt.Sprintf("%v", v))
                        sb.WriteString("; ")
                }
                sb.WriteString("}\n")
                for media, props := range r.media {
                        sb.WriteString(media)
                        sb.WriteString(" { ")
                        sb.WriteString(r.selector)
                        sb.WriteString(" { ")
                        for k, v := range props {
                                sb.WriteString(k)
                                sb.WriteString(": ")
                                sb.WriteString(fmt.Sprintf("%v", v))
                                sb.WriteString("; ")
                        }
                        sb.WriteString("} }\n")
                }
                for pseudo, props := range r.pseudo {
                        sb.WriteString(r.selector)
                        sb.WriteString(pseudo)
                        sb.WriteString(" { ")
                        for k, v := range props {
                                sb.WriteString(k)
                                sb.WriteString(": ")
                                sb.WriteString(fmt.Sprintf("%v", v))
                                sb.WriteString("; ")
                        }
                        sb.WriteString("}\n")
                }
        }
        return sb.String()
}

func injectStyleTag(document, css string) string {
        return strings.Replace(document, "</head>", "<style>\n"+css+"</style>\n</head>", 1)
}

func prettyHTML(input string) string {
        var out strings.Builder
        tokens := tokenizeHTML(input)
        depth := 0
        void := map[string]bool{
                "meta": true, "br": true, "hr": true, "img": true,
                "input": true, "link": true, "area": true, "col": true,
                "embed": true, "source": true, "track": true, "wbr": true,
        }

        for i := 0; i < len(tokens); i++ {
                raw := tokens[i]
                tok := strings.TrimSpace(raw)
                if tok == "" {
                        continue
                }
                if strings.HasPrefix(tok, "</") {
                        if depth > 0 {
                                depth--
                        }
                        out.WriteString(strings.Repeat("  ", depth))
                        out.WriteString(tok)
                        out.WriteString("\n")
                        continue
                }
                if strings.HasPrefix(tok, "<style") {
                        out.WriteString(formatStyleTag(tok, depth))
                        continue
                }
                if strings.HasPrefix(tok, "<script") {
                        out.WriteString(formatScriptTag(tok, depth))
                        continue
                }
                if strings.HasPrefix(tok, "<!") || strings.HasPrefix(tok, "<!--") {
                        out.WriteString(strings.Repeat("  ", depth))
                        out.WriteString(tok)
                        out.WriteString("\n")
                        continue
                }
                if strings.HasPrefix(tok, "<") {
                        nameRE := regexp.MustCompile(`^<([a-zA-Z0-9:-]+)`)
                        m := nameRE.FindStringSubmatch(tok)
                        name := ""
                        if len(m) > 1 {
                                name = strings.ToLower(m[1])
                        }
                        if !void[name] && i+1 < len(tokens) && strings.EqualFold(strings.TrimSpace(tokens[i+1]), "</"+name+">") {
                                out.WriteString(strings.Repeat("  ", depth))
                                out.WriteString(tok)
                                out.WriteString(strings.TrimSpace(tokens[i+1]))
                                out.WriteString("\n")
                                i++
                                continue
                        }
                        if i+2 < len(tokens) && !void[name] && strings.HasPrefix(tokens[i+2], "</") && strings.EqualFold(strings.TrimSpace(tokens[i+2]), "</"+name+">") {
                                out.WriteString(strings.Repeat("  ", depth))
                                out.WriteString(tok)
                                out.WriteString(strings.TrimSpace(tokens[i+1]))
                                out.WriteString(strings.TrimSpace(tokens[i+2]))
                                out.WriteString("\n")
                                i += 2
                                continue
                        }
                        out.WriteString(strings.Repeat("  ", depth))
                        out.WriteString(tok)
                        out.WriteString("\n")
                        if !void[name] && !strings.HasSuffix(tok, "/>") {
                                depth++
                        }
                        continue
                }
                out.WriteString(strings.Repeat("  ", depth))
                out.WriteString(raw)
                out.WriteString("\n")
        }
        return out.String()
}

func tokenizeHTML(input string) []string {
        var tokens []string
        i := 0
        for i < len(input) {
                if input[i] == '<' {
                        end := strings.IndexByte(input[i:], '>')
                        if end < 0 {
                                tokens = append(tokens, input[i:])
                                break
                        }
                        end += i
                        if strings.HasPrefix(input[i:], "<style") {
                                closeTag := strings.Index(input[i:], "</style>")
                                if closeTag >= 0 {
                                        tokens = append(tokens, input[i:i+closeTag+8])
                                        i = i + closeTag + 8
                                        continue
                                }
                        }
                        if strings.HasPrefix(input[i:], "<script") {
                                closeTag := strings.Index(input[i:], "</script>")
                                if closeTag >= 0 {
                                        tokens = append(tokens, input[i:i+closeTag+9])
                                        i = i + closeTag + 9
                                        continue
                                }
                        }
                        tokens = append(tokens, input[i:end+1])
                        i = end + 1
                } else {
                        nextTag := strings.IndexByte(input[i:], '<')
                        if nextTag < 0 {
                                tokens = append(tokens, strings.TrimSpace(input[i:]))
                                break
                        }
                        text := strings.TrimSpace(input[i : i+nextTag])
                        if text != "" {
                                tokens = append(tokens, text)
                        }
                        i += nextTag
                }
        }
        return tokens
}

func formatScriptTag(tag string, depth int) string {
        openEnd := strings.IndexByte(tag, '>')
        closeStart := strings.LastIndex(tag, "</script>")
        indent := strings.Repeat("  ", depth)
        if openEnd < 0 || closeStart < openEnd {
                return indent + tag + "\n"
        }
        var out strings.Builder
        out.WriteString(indent)
        out.WriteString(tag[:openEnd+1])
        out.WriteString("\n")
        body := strings.TrimSpace(tag[openEnd+1 : closeStart])
        if body != "" {
                out.WriteString(strings.Repeat("  ", depth+1))
                out.WriteString(body)
        }
        out.WriteByte('\n')
        out.WriteString(indent)
        out.WriteString(tag[closeStart:])
        out.WriteString("\n")
        return out.String()
}

func formatStyleTag(tag string, depth int) string {
        openEnd := strings.IndexByte(tag, '>')
        closeStart := strings.LastIndex(tag, "</style>")
        if openEnd < 0 || closeStart < openEnd {
                return strings.Repeat("  ", depth) + tag + "\n"
        }
        indent := strings.Repeat("  ", depth)
        var out strings.Builder
        out.WriteString(indent)
        out.WriteString(tag[:openEnd+1])
        out.WriteString("\n")
        content := strings.TrimSpace(tag[openEnd+1 : closeStart])
        for _, line := range strings.Split(content, "\n") {
                line = strings.TrimSpace(line)
                if line != "" {
                        out.WriteString(strings.Repeat("  ", depth+1))
                        out.WriteString(line)
                        out.WriteString("\n")
                }
        }
        out.WriteString(indent)
        out.WriteString(tag[closeStart:])
        out.WriteString("\n")
        return out.String()
}

// loadNvcheckerJSON reads a JSON file produced by check-updates.sh.
// Format: {"pkgname": "upstream_version", ...}
// This avoids running nvchecker a second time in the same workflow.
func loadNvcheckerJSON(path string) nvcheckerResult {
        result := make(nvcheckerResult)
        data, err := os.ReadFile(path)
        if err != nil {
                log.Printf("nvchecker JSON: cannot read %s: %v", path, err)
                return result
        }
        var obj map[string]string
        if err := json.Unmarshal(data, &obj); err != nil {
                log.Printf("nvchecker JSON: parse error: %v", err)
                return result
        }
        for name, ver := range obj {
                result[name] = ver
        }
        return result
}

// --- Main -----------------------------------------------------------

func main() {
        repoName := flag.String("repo", "", "repository name (curio or curio-alpha)")
        arch := flag.String("arch", "x86_64", "target architecture")
        r2URL := flag.String("r2-url", "", "R2 public URL (required, or set R2_PUBLIC_URL env)")
        pkgsDir := flag.String("pkgs-dir", "packages", "path to the packages directory")
        nvcheckerJSON := flag.String("nvchecker-json", "", "JSON file with upstream versions from check-updates.sh (avoids running nvchecker twice)")
        installURL := flag.String("install-url", "https://github.com/ancientcatz/curio-repository/raw/refs/heads/alpha/scripts/install.sh", "URL to the install script")
        outputFile := flag.String("o", "", "output file (default: stdout)")
        flag.Parse()

        if *repoName == "" {
                log.Fatal("-repo is required (e.g. curio or curio-alpha)")
        }

        // Resolve R2 URL: -r2-url flag takes priority, then R2_PUBLIC_URL
        // env var. No hardcoded default — must be provided by the caller.
        if *r2URL == "" {
                *r2URL = os.Getenv("R2_PUBLIC_URL")
        }
        if *r2URL == "" {
                log.Fatal("-r2-url flag or R2_PUBLIC_URL env var is required")
        }

        // Download and parse the pacman repo database.
        // We publish the bare .db form (no .db.tar.gz variant), matching
        // TUR's layout. The content is still gzip-compressed (repo-add
        // output), just without the .tar.gz extension.
        dbURL := fmt.Sprintf("%s/%s/%s/%s.db", *r2URL, *repoName, *arch, *repoName)
        msg := func(s string) { fmt.Fprintf(os.Stderr, "==> %s\n", s) }
        msg2 := func(s string) { fmt.Fprintf(os.Stderr, "  -> %s\n", s) }

        msg(fmt.Sprintf("Fetching repository database: %s", dbURL))
        entries, err := parsePacmanDB(dbURL)
        if err != nil {
                log.Fatalf("Failed to parse repo database: %v", err)
        }
        msg2(fmt.Sprintf("Found %d packages", len(entries)))

        // Get upstream versions from the JSON file written by check-updates.sh.
        // This avoids running nvchecker a second time (it was already run
        // by check-updates.sh in the same workflow).
        var nvResult nvcheckerResult
        if *nvcheckerJSON != "" {
                msg("Loading upstream versions from JSON...")
                nvResult = loadNvcheckerJSON(*nvcheckerJSON)
        } else {
                // Fallback: run nvchecker directly (for local development).
                msg("Checking for upstream updates...")
                nvResult = runNvchecker(*pkgsDir)
        }
        if len(nvResult) > 0 {
                msg2(fmt.Sprintf("Got %d upstream versions", len(nvResult)))
        } else {
                msg2("no upstream versions available")
        }

        // Build the package list with update status.
        var packages []Package
        for _, entry := range entries {
                pkg := Package{
                        Name:        entry.Name,
                        Version:     entry.Version,
                        Description: entry.Description,
                        Status:      "ok",
                }

                if upstream, ok := nvResult[entry.Name]; ok {
                        if upstreamIsNewer(entry.Version, upstream) {
                                pkg.Status = "update"
                                pkg.Available = upstream + " available"
                        }
                }

                packages = append(packages, pkg)
        }

        // Render the page.
        cfg := configForRepo(*repoName, *installURL)
        render := NewRenderer(cfg)
        html := render(packages)

        if *outputFile != "" {
                if err := os.WriteFile(*outputFile, []byte(html), 0644); err != nil {
                        log.Fatalf("Failed to write output: %v", err)
                }
                msg2(fmt.Sprintf("Written to %s", *outputFile))
        } else {
                fmt.Print(html)
        }
}
