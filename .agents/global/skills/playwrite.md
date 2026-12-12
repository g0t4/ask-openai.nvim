---
description: use Playwright MCP to inspect and verify browser UI behavior, responsive layouts, console errors, and end-to-end user flows
---

# Playwright testing with coding agents

Playwright gives an agent a real browser, which is useful for validating behavior that
cannot be established from source or `curl` alone: rendered layout, JavaScript state,
responsive behavior, accessibility, console errors, and complete user flows.

The official Playwright MCP server exposes browser operations as agent tools. It uses
the accessibility tree for normal interaction, so an agent can find and operate
semantic controls without guessing screen coordinates. Screenshots remain useful for
visual review, especially for canvas content or subjective polish.

## The workflow I use

1. Make the smallest source change and run the normal unit tests.
2. Rebuild or restart the service that owns the changed browser assets.
3. Navigate to the real application URL with `browser_navigate`.
4. Resize to the viewport that matters with `browser_resize`; test the user's actual
   constrained layout instead of only a generic desktop size.
5. Use the accessibility snapshot or `browser_find` to verify visible content and
   locate interactive controls.
6. Use `browser_evaluate` for objective rendered facts such as computed styles,
   bounding boxes, wrapping, clipping, scroll size, focus, and DOM state.
7. Use `browser_take_screenshot` for visual inspection, but pair it with measurable
   assertions whenever possible.
8. Check `browser_console_messages` for errors and distinguish new regressions from
   known noise such as a missing favicon.
9. Recheck neighboring layouts or flows, then commit only after the live page and
   automated tests agree.

For example, to verify a compact tab layout I resized the page to the actual recording
window (`960x540`) and evaluated every label's rendered line count plus
`scrollWidth > clientWidth`. That proved no label wrapped or clipped. A screenshot was
helpful confirmation, but the geometry was stronger evidence than eyeballing pixels.

## Which browser view to use

- Accessibility snapshots: default choice for navigation and interaction.
- DOM/computed geometry: exact layout, overflow, focus, and state assertions.
- Screenshots: appearance, spacing, canvas, charts, or comparison with a reference.
- Console/network evidence: diagnose failures that the rendered page hides.
- A real attached browser: authenticated or machine-specific state when explicitly
  intended; otherwise prefer an isolated browser context for repeatability.

Do not treat a screenshot as proof that a workflow works. Click the control, observe
the resulting state or request, and assert the outcome. Likewise, avoid sending secrets
through browser snapshots or screenshots when a narrower DOM assertion will do.

## Useful official documentation

- [Playwright MCP introduction](https://playwright.dev/mcp/introduction)
- [Playwright MCP installation](https://playwright.dev/mcp/installation)
- [Playwright MCP server and configuration](https://github.com/microsoft/playwright-mcp)
- [MCP screenshot tools](https://playwright.dev/mcp/tools/screenshots)
- [Playwright screenshots](https://playwright.dev/docs/screenshots)
- [Visual comparisons](https://playwright.dev/docs/test-snapshots)
- [Trace Viewer](https://playwright.dev/docs/trace-viewer)
- [Locator API](https://playwright.dev/docs/api/class-locator)

Vision mode adds coordinate-based mouse tools for interfaces that are not represented
in the accessibility tree. Keep accessibility-based interaction as the default and add
vision only when the page genuinely requires it:
[Playwright MCP vision mode](https://playwright.dev/mcp/vision-mode).
