# SIH 2026 — Disaster Management / Flood Control

## Structure

- `docs/prior-art-citations.docx` — literature review done before committing to the
  stillness-detection-over-mesh concept: what already exists in research and prior
  hackathon work, and where the honest gap actually is.
- `poc-dashboard/` — running proof of concept: a live dashboard reading mock device
  telemetry from Postgres/Supabase, classifying devices as active/stalled, and
  flagging distress clusters (3+ stalled devices within 150m). See its own README
  for setup.

## Status

POC built and running against a self-hosted Supabase instance; pending team review
before scoping the real product build.
