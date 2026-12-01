# Threat Model

Scope: the AWS resources and device-side components created by the scripts in this repository. JumpServer itself, the customer's VPC baseline, and device hardware are out of scope but listed as assumptions.

## Assets

| ID | Asset | Why it matters |
| --- | --- | --- |
| A1 | Shell access to edge devices (vehicles, benches) | Devices hold R&D data and control data-collection software |
| A2 | JumpServer bastion and its audit records | Single entry point for human access; evidence for audits |
| A3 | frp token | Authenticates every frpc client to frps |
| A4 | Private CA key (`~/.amp-edge/ca.key`) | Can issue device certificates trusted by IAM Roles Anywhere |
| A5 | Device certificate and private key | Exchanged for temporary AWS credentials |
| A6 | Metrics in Amazon Managed Service for Prometheus | Fleet health data used for alerts and decisions |

## Trust boundaries

1. Internet to CloudFront (HTTPS, engineers' browsers).
2. Internet to the NLB on TCP 443 (devices on cellular / NAT networks).
3. CloudFront VPC origin to JumpServer in a private subnet.
4. NLB to frps in a private subnet; JumpServer to frps device ports.
5. Device to IAM Roles Anywhere and Amazon Managed Service for Prometheus public endpoints.
6. CloudShell to the device (transfer of the device package).

## Threats and mitigations (STRIDE)

| ID | Threat | Category | Mitigation in this sample | Residual risk / recommendation |
| --- | --- | --- | --- | --- |
| T1 | Attacker scans and attacks the public device entry (NLB:443) | Spoofing, DoS | Only `frp-nlb-sg` allows `0.0.0.0/0`, TCP 443 only. frps requires a 256-bit token and enforces TLS by default (`transport.tls.force = true`). AWS Shield Standard covers the NLB. No EC2 instance has a public IP. | The port is reachable by design because device source IPs are not stable. Monitor frps logs and NLB active connections. |
| T2 | frp token leaks (for example, a vehicle unit is physically extracted, or the token is captured from shell history) | Spoofing, Elevation | The token is never printed or passed on the command line: frps writes it to `/etc/frp/frp-token` (mode 600), and frpc reads it from a file or a silent prompt and stores it in `/etc/frp/frpc.toml` (mode 600). `allowPorts` restricts the port range; `maxPortsPerClient = 4`; frps ports are only reachable from the JumpServer security group, so a rogue client cannot reach other devices or JumpServer. `--rotate-token` generates a new token. | A token holder can register multiple clients, exhaust the port pool, or occupy the port of an offline device so that JumpServer connects to a rogue host. Rotate the token on a schedule and after compromise; consider per-device authentication for large fleets. |
| T3 | Man-in-the-middle between frpc and frps (for example, DNS hijack on the device network) | Spoofing, Tampering | Tunnel is TLS-encrypted; SSH sessions inside the tunnel are separately encrypted end to end between JumpServer and the device. | frpc does not verify the frps certificate in this sample. For production, issue a frps certificate from a trusted CA and set `transport.tls.trustedCaFile` and `serverName` on frpc. |
| T4 | Web attacks against JumpServer, or weak transport on the web entry | Tampering, Elevation, Information disclosure | JumpServer has no public IP; port 80 accepts traffic only from the CloudFront VPC origins service security group; viewers are redirected to HTTPS. The script accepts a custom domain with an ACM certificate (minimum viewer protocol `TLSv1.2_2021`), an AWS WAF web ACL and a log bucket, and prints a warning for each one that is missing. | (1) Without a custom certificate, the default `*.cloudfront.net` certificate fixes the minimum viewer TLS version at TLSv1; use it only for testing. (2) CloudFront-to-origin traffic is HTTP. It travels over the VPC origin's managed network interface inside the VPC, not the internet, and the origin port is reachable only from the CloudFront service security group. For end-to-end TLS, install a trusted certificate matching the origin name on JumpServer and switch the VPC origin to https-only. (3) Without `-w` and `-l`, WAF and access logs are not configured. Keep JumpServer patched and enforce MFA; WAF does not replace application security. |
| T5 | Bypassing the bastion to reach servers directly | Elevation | Port 22 on managed EC2 servers (for example, the WorkNode instances in the architecture diagram) and the frps device ports accept traffic only from the JumpServer security group. | Review security groups periodically for drift. |
| T6 | Lack of accountability for operator actions | Repudiation | JumpServer session recording and command logs; CloudFront standard logs (`-l`) and WAF logs, with retention set by the customer (README suggests 90 days); frps logs keep the real device source IP (client IP preservation on the target group). | frps logs are kept locally for 30 days; ship them to CloudWatch Logs if longer retention is required. |
| T7 | Long-term AWS credentials stolen from a device | Information disclosure | No IAM users or access keys. Devices use IAM Roles Anywhere with X.509 certificates and 1-hour sessions. | Device private key is still a long-lived secret; 1-year certificate validity limits exposure. |
| T8 | Stolen device credentials used beyond metrics ingestion | Elevation | IAM role allows only `aps:RemoteWrite` on a single workspace ARN. Trust policy restricts `aws:SourceArn` to this trust anchor. | Init reuses same-named roles and policies; verify after deployment that the role has no other policies. |
| T9 | One device writes metrics impersonating another | Spoofing, Tampering | Each certificate CN equals the device name by convention. | All certificates map to one role and `instance` is a client-side label. Use `aws:PrincipalTag/x509Subject/CN` conditions or separate roles per fleet if this matters. |
| T10 | Private CA key compromise | Spoofing | Key generated with restrictive permissions (directory 700, file 600); README requires offline backup; CA is trusted only by this trust anchor; role scope as in T8. | Impact is limited to writing false metrics. Use enterprise PKI or AWS Private CA for larger fleets. |
| T11 | Device package (contains private key) intercepted | Information disclosure | Documented as a secret; transfer over an encrypted channel; delete intermediate copies. | For production, generate keys on the device or in a TPM and submit a CSR. |
| T12 | Supply-chain tampering of downloaded binaries | Tampering | frp, Prometheus, node_exporter and aws_signing_helper downloads are verified against published SHA-256 checksums before installation; downloads use HTTPS from official release locations. | Pin and review versions before upgrading. |
| T13 | Monitoring silently stops after network outage | DoS | systemd drop-in: `Restart=always`, `RestartSec=30s`, `StartLimitIntervalSec=0`, start after `network-online.target` and `time-sync.target`. The README section "Alerting on silent devices" recommends absence-based alerting (`absent_over_time`) because `up == 0` never fires for a device that stops reporting. | WAL buffering is bounded and Amazon Managed Service for Prometheus rejects samples older than one hour; outages longer than that lose samples. |
| T14 | Device-side exposures: local listeners, credential material on disk, shell output captured in session recordings | Information disclosure, Elevation | node_exporter (`9100`) and the Prometheus agent (`9090`) listen on `127.0.0.1` only. The device certificate, private key (`0600`) and AWS profile live under `/etc/amp-edge` (`0750`), owned by the Prometheus user; the frp token is only in `/etc/frp/frpc.toml` (`0600`). The installer and `fix-existing-prometheus.sh` print only variable names, never values, when they detect leftover `AWS_*` settings, so stale access keys do not appear in terminal output or JumpServer session recordings. | Anyone with root on the device can read the private key and frp token; use a TPM or secure element for the key and treat physical access to a vehicle unit as a credential exposure event. |

## Assumptions

- The customer's VPC, NAT gateway and routing follow AWS best practices.
- JumpServer is installed and patched by the customer; its administrator account is protected with MFA.
- Devices run a maintained Linux distribution with time synchronization.

## Out of scope

Bulk data transfer from vehicles, high availability of JumpServer and frps, and regulatory compliance assessments (for example UN R155 or GB 44495) are out of scope for this sample.
