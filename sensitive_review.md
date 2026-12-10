# Sensitive Review Notes (public repo)

This repo is **public**. This file records what has been reviewed and explicitly
approved as shareable, so future commits/recaps don't re-litigate it (and so nothing
else sneaks in unreviewed).

## Approved as shareable (values intentionally NOT listed here)

- **Hostnames of my demo/inference servers** (e.g. `build21`, `paxy`, `pi1`–`pi8`,
  `build13`, and the `ask.lan` alias that points at whichever host is running the
  service). These appear in my videos/demos, so they are not secret.
- **LAN top-level info** for those demo servers (hostnames, subnet-level addressing,
  service ports). These show up in all my course material.
- **Passwordless SSH** to the hosts above (`ssh build21`, `ssh paxy`, `ssh pi1`,
  `ssh build13`, `ssh ask.lan`, etc.) is OK to reveal — the machines are demo/teaching
  boxes, not production.
- **Passwordless/tokenless API access** to the inference servers is OK to reveal
  (same reasoning: demo machines, primarily for teaching).
- **Systemd service names** for models and `rag.service` — OK to show. I don't use
  sensitive values inline in any service unit, so the unit names are inert.
- **GPU inventory/model names** of the demo machines — already visible in demos.

## Watch out for (not yet approved / genuinely sensitive)

- **GPU hardware UUIDs** (`nvidia-smi -L` style `GPU-…` identifiers) — don't commit
  these; they're hardware-identifying and serve no purpose in docs.
- **Private/absolute filesystem paths** (`/home/<user>/…`, `/Users/…`, private repo
  paths) — prefer `~/…` or env vars (e.g. `$dropbox_sync_dir`).
- **API keys / tokens / passwords / cookies** — never inline, even for demo hosts;
  keep them in env vars or untracked config.
- **Personal accounts, emails, Dropbox sync paths, private repo URLs** — assume
  sensitive unless noted here.
- **Benchmark/recap prose** is the usual leak vector (environment "facts discovered"
  sections tend to record hostnames, IPs, service names, ssh setup). Recap before
  pushing.

## Hygiene

- Run **gitleaks** (or equivalent secret scanner) over new commits before pushing,
  especially recaps under `.agents/`.
- Known gitleaks gotcha: the `generic-api-key` rule false-positives on prose shaped
  like "<…>token <word>…, <10+ char word>." (keyword `token` + comma + a long
  word looks like `token = secret`). The RAG recap was rephrased to avoid it; keep
  secret-ish keywords away from `:`/`,` + long words in docs.
- Note: hostnames like `build21.lan` and service URLs already exist in tracked files
  (e.g. `lua/ask-openai/config/init.lua`) on `origin/master`, so those are baseline,
  not new disclosures.

## Push & history policy

- **Never push.** Agents must never run `git push`; pushing is the user's own checklist
  gate (they review first). Committing locally is fine.
- **Rewriting *unpushed* local history is OK** when it removes a sensitive leak or a
  false-positive trigger (e.g. the 2026-12-10 rebase that rephrased a recap line to
  silence a gitleaks false positive across the unpushed commits). Only unpushed commits
  — never rewrite anything already on `origin/master`.
