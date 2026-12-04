# AWS 3-Tier Architecture – Scalable, Secure Feedback App

A highly available Python (Flask) feedback application deployed on AWS using a classic **3-tier architecture**: Nginx web tier, Flask application tier and Amazon RDS MySQL database tier. Each tier sits in its own subnets across two Availability Zones and is reached through an Application Load Balancer.

The architecture was first built by hand in the AWS Console as **Guvi Project-01**, with screenshot evidence for every step. It was then codified in **Terraform** so the whole stack can be recreated with one command.

![Architecture](docs/architecture.png)

---

## Contents

- [Architecture](#architecture)
- [Repository layout](#repository-layout)
- [Deploy with Terraform](#deploy-with-terraform)
- [How it was built in the console](#how-it-was-built-in-the-console)
- [Security design](#security-design)
- [Validation](#validation)
- [Bonus: Auto Scaling](#bonus-auto-scaling)
- [Troubleshooting notes](#troubleshooting-notes)
- [Cost and cleanup](#cost-and-cleanup)

---

## Architecture

| Layer | AWS resources | Placement |
|---|---|---|
| Edge | Internet Gateway, **public ALB** `web-public-alb` (HTTP 80) | Public subnets, 2 AZs |
| Web tier | EC2 Ubuntu + **Nginx** (serves `index.html`, proxies `/api/`), launch template + **Auto Scaling group** | `public-web-1a/1b` (10.0.1.0/24, 10.0.2.0/24) |
| App tier | **Internal ALB** `app-internal-alb` -> EC2 Ubuntu + **Flask** on port 5000 (systemd) | `private-app-1a/1b` (10.0.3.0/24, 10.0.4.0/24) |
| Data tier | **Amazon RDS MySQL 8.4**, private, encrypted | `private-db-1a/1b` (10.0.5.0/24, 10.0.6.0/24) |
| Access | **EC2 Instance Connect Endpoint**, giving browser SSH with no bastion host and no public port 22 | `private-app-1a` |
| Egress | **NAT Gateway** + Elastic IP for outbound-only traffic from the app tier | `public-web-1a` |

**Request flow**

```
Browser ─HTTP:80─▶ Public ALB ─▶ Nginx (web tier)
                                   │  POST /api/submit
                                   ▼
                           Internal ALB ─:5000─▶ Flask (app tier) ─:3306─▶ RDS MySQL
```

The trailing slash in `proxy_pass http://<internal-alb>/;` strips the `/api` prefix, so `/api/submit` arrives at Flask as `/submit`.

**Route tables**

| Route table | Subnets | Default route |
|---|---|---|
| `public-rt` | public-web-1a/1b | `0.0.0.0/0 -> Internet Gateway` |
| `private-app-rt` | private-app-1a/1b | `0.0.0.0/0 -> NAT Gateway` |
| `private-db-rt` | private-db-1a/1b | local only (no internet path) |

---

## Repository layout

```
.
├── app/
│   ├── index.html          # Feedback form (web tier)
│   ├── nginx.conf          # Nginx site + /api/ reverse proxy (placeholder replaced with internal ALB DNS)
│   └── app.py              # Flask API; DB settings come from environment variables
├── terraform/
│   ├── versions.tf         # Terraform + AWS provider
│   ├── variables.tf        # Region, CIDRs, sizes, ASG limits, db_password (sensitive)
│   ├── network.tf          # VPC, 6 subnets, IGW, EIP, NAT, 3 route tables
│   ├── security.tf         # Chained security groups + EC2 Instance Connect Endpoint
│   ├── database.tf         # DB subnet group + RDS MySQL
│   ├── alb.tf              # Public + internal ALBs, target groups, listeners
│   ├── compute.tf          # Flask instances, web launch template, ASG, CPU target tracking
│   ├── outputs.tf          # App URL, ALB/RDS endpoints, IDs
│   ├── terraform.tfvars.example
│   └── templates/          # User-data bootstrap scripts (web + app)
├── deploy.sh               # One-click: install Terraform, create / destroy / test
└── docs/
    ├── architecture.png
    ├── Project-01-Report.pdf   # Full step-by-step report with 74 screenshots
    └── screenshots/
```

The application files come from the course repo [Vennilavanguvi/Three-Tier-Architecture](https://github.com/Vennilavanguvi/Three-Tier-Architecture). `app.py` was changed to read DB credentials from environment variables, so no password is stored in code.

---

## Deploy with Terraform

### One command (recommended): `deploy.sh`

Open **AWS CloudShell** in `ap-south-1`. It's already logged in to your account. Then run:

```bash
curl -sO https://raw.githubusercontent.com/Guhan-D/aws-three-tier-architecture/main/deploy.sh
bash deploy.sh
```

The script installs Terraform and git if they're missing, checks your AWS login, and pulls this repo. It then shows what already exists and gives you a menu:

| Option | What it does |
|---|---|
| 1 Create | Builds the full stack with Terraform. If an old console-built `three-tier-vpc` exists, it offers to delete it first because the names clash. It asks for the RDS password, shows the plan, and waits for you to type `yes`. Afterwards it **tests the live URL and the `/api/submit` → RDS path** and prints the app URL. |
| 2 Delete Terraform stack | Runs `terraform destroy` after you type `yes` |
| 3 Delete old console stack | Removes everything inside the console-built VPC in the right order: ASG, ALBs, EC2, EICE, RDS, NAT/EIP, IGW, subnets, route tables, SGs and the VPC |
| 4 Plan only | Previews the changes and creates nothing |
| 5 Post-deployment tests | Checks ALB target health, Auto Scaling, the web page and API submit. It **confirms the submitted row is stored in RDS** by querying from the private app server through the Instance Connect Endpoint. It also checks the Flask service and NAT internet access, tests security-group isolation (web → RDS and web → Flask blocked, web → internal ALB allowed) and confirms RDS is private. It prints a PASS/FAIL table, and it also runs automatically after Create. |

The script is safe to re-run. If the CloudShell session drops, run `bash deploy.sh` again and pick the same option; it carries on from where it stopped. The full log is in `~/three-tier-deploy.log`.

### Manual

**Prerequisites:** Terraform 1.5 or later, and AWS credentials allowed to create VPC, EC2, ELB, Auto Scaling and RDS resources.

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars   # optional: adjust sizes / region
export TF_VAR_db_password='choose-a-strong-password'

terraform init
terraform validate
terraform plan
terraform apply        # ~10-15 min (RDS + NAT Gateway take the longest)

terraform output app_url
```

What the user data does, so there are no manual steps:

- **App servers:** install Python venv, Flask and PyMySQL, then write `app.py` plus a root-only `/etc/flask.env` with the DB settings. They wait for RDS, create `feedbackdb.feedback` if it doesn't exist, and start `flask.service`.
- **Web servers (ASG):** install Nginx, write `index.html`, and write `nginx.conf` with the internal ALB DNS name substituted in.

Tear down with `terraform destroy`.

> Never commit `terraform.tfvars`, `*.tfstate` or any password. They are listed in `.gitignore`.

---

## How it was built in the console

| Task | What was done |
|---|---|
| 1. Networking | VPC `10.0.0.0/16`, 6 × /24 subnets over 2 AZs, IGW, Elastic IP + NAT Gateway, 3 route tables with associations |
| 2. Web tier | 2 × Ubuntu t2.micro in public subnets, Nginx, `index.html` deployed |
| 3. App tier | 2 × Ubuntu in private subnets (no public IP), reached via EC2 Instance Connect Endpoint; Flask + PyMySQL in a venv, systemd service on :5000 |
| 4. Database | RDS MySQL 8.4 `db.t3.micro`, DB subnet group, not publicly accessible; `feedbackdb` + `feedback` table created from the app server |
| 5. Security | Six security groups chained by SG reference (see below) |
| 6. Public ALB | `web-tg` (HTTP 80, `/` health check) + internet-facing ALB in the public subnets |
| 7. Internal ALB | `app-tg` (HTTP 5000) + internal ALB in the private app subnets |
| 8. Reverse proxy | Repo `nginx.conf` deployed with the internal ALB DNS in `proxy_pass` |
| 9. RDS integration | Feedback submitted in the browser and confirmed with SQL |
| 10. Validation | End-to-end test + negative security test |
| Bonus | Launch template with user data + Auto Scaling group with CPU target tracking |

The full walkthrough with 74 captioned screenshots is in [docs/Project-01-Report.pdf](docs/Project-01-Report.pdf).

---

## Security design

Every inbound rule references the security group of the tier in front of it, never a broad CIDR:

| Security group | Inbound |
|---|---|
| `alb-sg` | TCP 80 from `0.0.0.0/0` |
| `web-sg` | TCP 80 from `alb-sg`; TCP 22 from `eice-sg` |
| `internal-alb-sg` | TCP 80 from `web-sg` |
| `app-sg` | TCP 5000 from `internal-alb-sg`; TCP 22 from `eice-sg` |
| `db-sg` | TCP 3306 from `app-sg` |
| `eice-sg` | none (outbound only) |

Other hardening:

- No SSH key pairs and no public SSH. Admin access goes through the EC2 Instance Connect Endpoint and is IAM-authenticated.
- The database tier has no route to the internet.
- RDS is private, with storage encryption in the Terraform build.
- IMDSv2 is required on all instances in the Terraform build.
- DB credentials are kept out of source code and stored in a root-only environment file.

---

## Validation

| Check | Result |
|---|---|
| App reachable at the public ALB DNS | ✅ |
| Form submission -> "Feedback submitted successfully!" | ✅ |
| Nginx -> internal ALB -> Flask | ✅ |
| Rows stored in RDS (`SELECT * FROM feedback`) | ✅ |
| Web tier -> RDS:3306 directly | 🚫 blocked (timeout) |
| Web tier -> Flask:5000 directly | 🚫 blocked (timeout) |
| All targets healthy in `web-tg` and `app-tg` | ✅ |

| Application via public ALB | SQL output in RDS |
|---|---|
| ![app](docs/screenshots/56_app_via_public_alb.jpg) | ![sql](docs/screenshots/59_sql_proof.jpg) |

| Security negative test | Web tier targets healthy (incl. ASG) |
|---|---|
| ![sg](docs/screenshots/60_sg_negative_test.jpg) | ![tg](docs/screenshots/73_asg_tg_healthy.jpg) |

---

## Bonus: Auto Scaling

- **Launch template `web-lt`:** Ubuntu, t2.micro, `web-sg`, no key pair. Its user data bootstraps Nginx and the reverse proxy.
- **Auto Scaling group `web-asg`:** spans both public subnets and is attached to `web-tg`. It uses EC2 + ELB health checks with a 300 s grace period, and runs **min 1 / desired 2 / max 4** instances.
- **Target tracking policy:** keeps average CPU at 50%.

New instances become Healthy behind the public ALB with no manual configuration.

---

## Troubleshooting notes

| Symptom | Cause / fix |
|---|---|
| `CreateVpc` denied in us-east-1 | The Guvi practice account policy only allows ap-south-1; deploy there |
| ALB name `internal-...` rejected | ALB names can't start with `internal-`; renamed to `app-internal-alb` |
| `nginx -t`: *host not found in upstream* | The internal ALB was still provisioning; retry once its DNS name resolves |
| ASG scaling policy failed, no instances launched | First ASG in the account, so the AutoScaling service-linked role was still propagating. Re-add the policy and change the desired capacity once to start launches |
| `pip install` fails on Ubuntu 24.04+ (PEP 668) | Use a virtual environment (`python3 -m venv`) |

---

## Cost and cleanup

The NAT Gateway, two ALBs, RDS and the EC2 instances are billed per hour. Destroy the stack when you're done (`terraform destroy`).

For a console build, delete resources in this order:

1. ASG and launch template
2. ALBs and target groups
3. EC2 instances and the EC2 Instance Connect Endpoint
4. RDS and the DB subnet group
5. NAT Gateway, then release the Elastic IP
6. Security groups, subnets, route tables, IGW and VPC

---

**Author:** Guhan Dhanasekar, IT Infrastructure Engineer · Guvi AWS course, Project-01
