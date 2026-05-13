#!/usr/bin/env python3
"""Audit AuditMarket.sol using Claude and save the report as audit-report.md."""

import anthropic
import os
import pathlib

# Load API key from .env if not already in environment
if not os.environ.get("ANTHROPIC_API_KEY"):
    env_file = pathlib.Path(__file__).parent / ".env"
    if env_file.exists():
        for line in env_file.read_text().splitlines():
            if line.startswith("ANTHROPIC_API_KEY="):
                os.environ["ANTHROPIC_API_KEY"] = line.split("=", 1)[1].strip()
                break
    if not os.environ.get("ANTHROPIC_API_KEY"):
        raise SystemExit(
            "ANTHROPIC_API_KEY not set.\n"
            "Export it or add ANTHROPIC_API_KEY=sk-ant-... to agentaudit/.env"
        )

CONTRACT = pathlib.Path(__file__).parent / "src" / "AuditMarket.sol"
REPORT   = pathlib.Path(__file__).parent / "audit-report.md"

code = CONTRACT.read_text()

client = anthropic.Anthropic()

print("Sending AuditMarket.sol to Claude for security audit...")

message = client.messages.create(
    model="claude-opus-4-7",
    max_tokens=8096,
    messages=[
        {
            "role": "user",
            "content": f"""You are a senior smart-contract security auditor. Perform a thorough security audit of the Solidity contract below.

```solidity
{code}
```

Produce a professional audit report in Markdown with the following structure:

# AuditMarket Security Audit Report

## Executive Summary
Brief overview, overall risk rating, and key findings count by severity.

## Scope
Contract name, compiler version, and key dependencies.

## Findings

For each finding use this format:

### [SEVERITY-N] Title
**Severity:** Critical / High / Medium / Low / Informational
**Location:** `filename.sol:line`
**Description:** What the issue is and why it matters.
**Proof of Concept:** Minimal code path or scenario that triggers the issue (if applicable).
**Recommendation:** How to fix it.

Severity levels: Critical > High > Medium > Low > Informational.

## Architecture Notes
Any structural observations not classified as vulnerabilities.

## Recommendations Summary
Numbered action list ordered by priority.

Be precise and concise. Do not invent issues that do not exist.""",
        }
    ],
)

report = message.content[0].text
REPORT.write_text(report)
print(f"Audit report saved to {REPORT}")
