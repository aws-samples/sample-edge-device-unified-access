# Sample: Unified Access Platform for Intelligent Vehicle R&D Edge Devices

[![License: MIT-0](https://img.shields.io/badge/License-MIT--0-yellow.svg)](LICENSE)

This sample shows how to give engineers secure, audited remote access to edge devices that have no fixed public IP address, such as road-test vehicles on cellular networks (behind carrier-grade NAT) and lab benches behind corporate NAT, and how to collect host metrics from the same devices without storing long-term AWS access keys on them.

It accompanies a two-part blog series published on the AWS China Blog (in Chinese):

1. *Building a Unified Access Platform for Intelligent Vehicle R&D Edge Devices (Part 1): Secure Remote Operations with Amazon CloudFront, Network Load Balancer and JumpServer*
2. *Building a Unified Access Platform for Intelligent Vehicle R&D Edge Devices (Part 2): Device Monitoring without Long-Term Access Keys Using IAM Roles Anywhere and Amazon Managed Service for Prometheus*

> **Important:** This is sample code, for non-production usage. You should work with your security and legal teams to meet your organizational security, regulatory and compliance requirements before deployment. Deploying this sample creates AWS resources that incur charges.

## Architecture

![Overall architecture](docs/architecture/overview.png)

The platform has two independent channels. Both are initiated by the device over outbound TCP 443, so the site network needs no inbound ports.

| Channel | What it does | AWS services |
| --- | --- | --- |
| Remote access | Engineers open a browser, sign in to a JumpServer bastion in a private subnet, and get an SSH session to any authorized device. Devices keep a reverse tunnel (frp) to the cloud. All sessions are recorded. | Amazon CloudFront (VPC origins), AWS WAF, Elastic Load Balancing Network Load Balancer, Amazon EC2 |
| Monitoring | node_exporter metrics are written by a Prometheus agent to Amazon Managed Service for Prometheus with SigV4. Devices hold only an X.509 certificate and exchange it for 1-hour credentials through IAM Roles Anywhere. | IAM Roles Anywhere, Amazon Managed Service for Prometheus, Amazon Managed Grafana, AWS IAM Identity Center |

Detailed diagrams: [remote access](docs/architecture/remote-access.png), [monitoring](docs/architecture/monitoring.png). The editable source is [docs/architecture/edge-unified-access.drawio](docs/architecture/edge-unified-access.drawio).

## Repository layout

```
remote-access/
  setup-cloudfront-jumpserver.sh   Web entry: CloudFront VPC origin + distribution for JumpServer
  setup-frp-server.sh              Install frps on an EC2 instance in a private subnet
  setup-frp-nlb.sh                 Device entry: internet-facing NLB (TCP 443) -> frps:7000
  setup-frp-client.sh              Install frpc on a device (x86_64 / aarch64 / armv7l)
  test-frp-link.sh                 Check reachability of the device entry from any machine
monitoring/
  setup-amp-edge.sh                Run in AWS CloudShell: one-time init, then one package per device
  fix-existing-prometheus.sh       Onboard a device that already runs a distro-packaged Prometheus
docs/architecture/                 Architecture diagrams
tests/run-tests.sh                 Static checks (bash syntax, ShellCheck, hard-coded IDs)
THREAT-MODEL.md                    Threats, mitigations and residual risks
```

## Prerequisites

- An AWS account and a Region where all services are available (the sample was validated in Asia Pacific (Tokyo)). Amazon Managed Service for Prometheus and Amazon Managed Grafana are not available in the AWS China Regions.
- A VPC with private subnets, a NAT gateway, and at least one public subnet whose default route points to an internet gateway. DNS resolution and DNS hostnames enabled. If VPC Block Public Access (BPA) is enabled in the Region, the internet-facing NLB needs an `allow-bidirectional` exclusion; `setup-frp-nlb.sh` detects this, asks for confirmation (or `-b` to skip the prompt) and creates subnet-level exclusions for the NLB public subnets only.
- In the private subnets: an EC2 instance running [JumpServer](https://github.com/jumpserver/jumpserver) (listening on port 80) and an EC2 instance for frps.
- AWS CloudShell (recommended) or AWS CLI v2 with credentials for the target account.
- Devices: Linux with systemd, root access, curl, tar and sha256sum; outbound HTTPS; working DNS and NTP.

Validated versions: JumpServer v4.x, frp v0.71.0, Prometheus 3.13.2 (LTS), node_exporter 1.11.1, aws_signing_helper 1.8.5.

## Deploy the remote access channel

1. Create the web entry (CloudShell). Use a custom domain with an ACM certificate in us-east-1, an AWS WAF web ACL (CLOUDFRONT scope) and a log bucket:

   ```bash
   bash remote-access/setup-cloudfront-jumpserver.sh -r <region> -i <jumpserver-instance-id> \
     -d <bastion.example.com> -c <acm-certificate-arn> \
     -w <web-acl-arn> -l <log-bucket>.s3.amazonaws.com
   ```

   With a custom certificate the distribution enforces `TLSv1.2_2021` for viewers. Without `-d`/`-c` the script falls back to the default `*.cloudfront.net` certificate, whose minimum viewer TLS version is fixed at TLSv1; use that only for testing. The log bucket must have ACLs enabled for CloudFront standard logging.

   Then configure JumpServer for the domain. Without both settings, the web terminal cannot connect:

   - Add the domain to `DOMAINS` in `/opt/jumpserver/config/config.txt` on the JumpServer host (append with a comma if the line already exists) and restart JumpServer.
   - In the JumpServer web console, go to System settings > Terminal management > Endpoint management and set `Endpoint.host` to the same domain. Do not leave it empty: the origin request policy does not forward the viewer's `Host` header, so JumpServer cannot derive the domain itself.

   Set a lifecycle rule on the log bucket (for example, expire objects after 90 days) and a retention period on the CloudWatch Logs group used for WAF logs (log group names must start with `aws-waf-logs-`).

2. Install frps (on the frps instance). The script enforces TLS (`transport.tls.force = true`) and writes a random token to `/etc/frp/frp-token` (mode 600). It prints only the file path, not the token:

   ```bash
   sudo bash remote-access/setup-frp-server.sh
   ```

3. Create the device entry (CloudShell):

   ```bash
   bash remote-access/setup-frp-nlb.sh -i <frps-instance-id> -j <jumpserver-security-group-id>
   ```

4. Copy `/etc/frp/frp-token` to each device over an encrypted channel (for example JumpServer SFTP), then install frpc with a port from your port plan (for example 6001–6099 for vehicles). Running the script without arguments prompts for the token without echoing it.

   ```bash
   sudo FRP_TOKEN_FILE=/root/frp-token bash remote-access/setup-frp-client.sh <nlb-dns-name> 6001 car-001
   rm /root/frp-token   # the token is now stored in /etc/frp/frpc.toml (mode 600)
   ```

5. In JumpServer, add each device as an SSH asset with address `<frps private IP>` and its mapped port, and grant access by asset node.

To rotate the token, run `sudo bash remote-access/setup-frp-server.sh --rotate-token` on frps and update every device during a maintenance window. Keep `frp-nlb-sg` as the only security group rule open to `0.0.0.0/0`. Suggested WAF rules: IP reputation, known bad inputs, SQLi, core and Linux rule sets, and rate limits.

## Deploy the monitoring channel

1. In the console, create an Amazon Managed Service for Prometheus workspace, and optionally an Amazon Managed Grafana workspace (IAM Identity Center authentication, service-managed permissions with the Prometheus data source).
2. One-time init in CloudShell, in the workspace Region. This creates a least-privilege IAM role (`aps:RemoteWrite` on this workspace only), a private CA, a trust anchor and a profile:

   ```bash
   bash monitoring/setup-amp-edge.sh init -w <workspace-id> -r <region>
   ```

   Back up `~/.amp-edge/ca.key` offline immediately.

3. Issue a device package and install it on the device:

   ```bash
   bash monitoring/setup-amp-edge.sh device car-001 365
   # copy ~/.amp-edge/devices/device-car-001.tar.gz to the device over an encrypted channel, then:
   tar xzf device-car-001.tar.gz && cd car-001 && sudo bash install-edge-collector.sh
   ```

4. Verify data arrives (`up` returns 1), then import Grafana dashboard 1860 (Node Exporter Full).

Device-side listeners are bound to loopback only: node_exporter on `127.0.0.1:9100` and the Prometheus agent on `127.0.0.1:9090`. Neither has authentication, so do not expose them on other interfaces.

### Alerting on silent devices

When a device loses power or network, its series stop arriving; `up == 0` never fires because no sample is written. Alert on absence instead, with one rule per expected device (generate the rules from your fleet inventory):

```promql
absent_over_time(up{instance="car-001"}[10m])
```

Amazon Managed Service for Prometheus rejects samples older than one hour, so only short outages are backfilled from the agent WAL; longer offline history needs a separate local store.

For devices that already run a distro-packaged Prometheus, review `monitoring/fix-existing-prometheus.sh` before use: it removes the distro node_exporter package to free port 9100.

## Security considerations

Read [THREAT-MODEL.md](THREAT-MODEL.md) before deploying. Key points:

- All devices share one frp token. Rotate it on a schedule and after any suspected device compromise.
- The sample enables TLS between frpc and frps but does not configure server certificate verification (`transport.tls.trustedCaFile`). Configure it for production.
- Device private keys are generated in CloudShell and shipped in the device package. Treat the package as a secret. For production, generate keys on the device (or in a TPM) and submit a CSR.
- All device certificates map to the same IAM role, so a device can write metrics labeled as another device.
- JumpServer and frps are single instances in this sample.

## Clean up

Remove resources in dependency order.

AWS side: the WAF web ACL association; the NLB listener, load balancer, target group and `frp-nlb-sg`; any VPC Block Public Access exclusions the NLB script created (`aws ec2 describe-vpc-block-public-access-exclusions`, then `delete-vpc-block-public-access-exclusion --exclusion-id <id>` for each one tagged with the NLB name); the CloudFront distribution (disable, wait for `Deployed`, then delete); the VPC origin; the remaining security group rules on the frps and JumpServer instances; the CloudFront log bucket and WAF log group if you created them. Then the Roles Anywhere profile and trust anchor, the IAM role and policy, and the Grafana and Prometheus workspaces. Deleting the Prometheus workspace permanently deletes its metrics.

Device side: `sudo systemctl disable --now frpc prometheus node_exporter`, then remove `/etc/frp`, `/etc/amp-edge` (device certificate, private key and AWS profile), `/etc/prometheus`, `/var/lib/prometheus-agent`, the systemd units and drop-ins under `/etc/systemd/system/`, and the binaries in `/usr/local/bin`. Delete the device from JumpServer. In CloudShell, remove `~/.amp-edge` and destroy the offline CA key copy according to your key management process.

## Testing

```bash
bash tests/run-tests.sh
```

The script checks bash syntax and runs ShellCheck. End-to-end validation was performed manually in a test account.

## Security

See [CONTRIBUTING](CONTRIBUTING.md#security-issue-notifications) for more information.

## License

This sample is licensed under the MIT-0 License. See the [LICENSE](LICENSE) file. Third-party software that the scripts download is listed in [THIRD-PARTY-LICENSES](THIRD-PARTY-LICENSES).
