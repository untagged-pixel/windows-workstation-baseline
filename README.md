# Windows Workstation Baseline

## Purpose
Reusable PowerShell baseline script that applies a deterministic Windows workstation configuration.

## Scope
- Registry-based UX hardening
- HKCU-first bias
- Apply / Status / Rollback workflow
- State capture for reversibility

## Usage

Apply:
.\src\Baseline-Workstation.ps1 -Apply

Status:
.\src\Baseline-Workstation.ps1 -Status

Rollback:
.\src\Baseline-Workstation.ps1 -Rollback

## Design Principles
- Idempotent
- Reversible
- Low blast radius
- Explicit state tracking

## Evidence
See docs/TEST_RESULTS.md and logs/v1.0.0 after validation.
