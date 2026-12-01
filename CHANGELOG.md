# Changelog

## [1.0.1] - 2026-12-01

### Security
- The device installer and `fix-existing-prometheus.sh` print only variable names when they detect leftover `AWS_*` environment settings, so existing secret values are not echoed to the terminal or captured in session recordings.
- The Prometheus agent now listens on `127.0.0.1:9090` only.

### Changed
- `setup-frp-nlb.sh` no longer creates a VPC-wide Block Public Access exclusion silently. It asks for confirmation (or `-b`) and creates subnet-level exclusions for the NLB public subnets only.
- README: alerting on silent devices (`absent_over_time`), device-side listeners, and a cleanup section that covers BPA exclusions and device-side components. Threat model T13/T14 updated accordingly.
- Pinned the suggested `shellcheck-py` version; removed the GitLab CI file from the published repository.

## [1.0.0] - 2026-11-30

### Added
- Remote access channel: CloudFront VPC origin for JumpServer, NLB device entry, frps and frpc installers, link test script.
- Monitoring channel: IAM Roles Anywhere bootstrap, per-device package generator, onboarding script for devices with an existing Prometheus.
- Architecture diagrams, threat model and static checks.
