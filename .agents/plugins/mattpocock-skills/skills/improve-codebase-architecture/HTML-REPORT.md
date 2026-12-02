# HTML Report Format

The architectural review is rendered as a single self-contained HTML file in the OS temp directory. Tailwind and Mermaid come from CDNs. Mix Mermaid (for call graphs/dependencies/sequences) with hand-built divs and inline SVG (for mass diagrams, cross-sections, deep-module boxes).

## Scaffold

```html
<!doctype html>
<html lang="en">
  <head>
    <meta charset="utf-8" />
    <title>Architecture review for {{repo name}}</title>
    <script src="https://cdn.tailwindcss.com"></script>
    <script type="module">
      import mermaid from "https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.esm.min.mjs";
      mermaid.initialize({ startOnLoad: true, theme: "neutral", securityLevel: "loose" });
    </script>
    <style>
      .seam { stroke-dasharray: 4 4; }
      .leak { stroke: #dc2626; }
      .deep { background: linear-gradient(135deg, #0f172a, #1e293b); }
    </style>
  </head>
  <body class="bg-stone-50 text-slate-900 font-sans">
    <main class="max-w-5xl mx-auto px-6 py-12 space-y-12">
      <header>...</header>
      <section id="candidates" class="space-y-10">...</section>
      <section id="top-recommendation">...</section>
    </main>
  </body>
</html>
```

## Structure & Tone

- **Header**: Repo name, date, compact legend (solid box = module, dashed line = seam, red arrow = leakage, thick dark box = deep module). No intro paragraph.
- **Candidate card (`<article>`)**: Title, badge row (`Strong` emerald / `Worth exploring` amber / `Speculative` slate + dependency category), monospaced files list, side-by-side Before/After diagram (~320px tall), 1-sentence Problem, 1-sentence Solution, ≤6-word Wins bullets using `codebase-design` terms, optional amber decision-conflict callout.
- **Top recommendation**: One larger card naming the candidate, one sentence why, anchor link to its card.
- **Vocabulary**: Use `module`, `interface`, `implementation`, `depth`, `deep`, `shallow`, `seam`, `adapter`, `leverage`, `locality` — never drift to component/service/API/boundary.
