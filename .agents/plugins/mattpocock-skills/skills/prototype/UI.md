# UI Prototype

Generate **3 structurally different UI variations** (max 5) on a single surface, switchable via a compact switcher bar, so the user can compare layouts and pick or combine elements before throwing the rest away.

## Process

1. **Prefer embedding into the existing surface** so variants butt up against real surrounding chrome, data, and density. Only create a standalone prototype surface if none exists.
2. **Make variants structurally different** (different layout, hierarchy, and primary affordance — not just colour/copy tweaks).
3. **Wire a clean variant switcher** (hidden or removed from production builds).
4. **Hand it over**, capture the winning verdict, fold the winner properly into production code, and drop the losing variants and switcher from `main`.
