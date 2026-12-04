#!/usr/bin/env bash
# =============================================================================
#  AWS 3-Tier Architecture - one-click deploy / destroy (Terraform)
#  Repo: https://github.com/Guhan-D/aws-three-tier-architecture
#
#  Run in AWS CloudShell (recommended - already logged in to AWS):
#     curl -sO https://raw.githubusercontent.com/Guhan-D/aws-three-tier-architecture/main/deploy.sh
#     bash deploy.sh
#
#  What it does:
#    1. Installs Terraform / git if missing
#    2. Checks your AWS login and region
#    3. Clones (or updates) the project
#    4. Shows what already exists and asks what you want to do:
#         - Create the full stack with Terraform (optionally deleting the old
#           console-built stack first)
#         - Delete the Terraform stack
#         - Delete only the old console-built stack
#         - Plan only (preview, creates nothing)
#         - Show status / app URL
#    5. After creating, runs post-deployment tests: ALB target health, Auto Scaling,
#       web page, API submit, the row really stored in RDS, Flask service, NAT,
#       security-group isolation and RDS privacy - then prints a PASS/FAIL table
#
#  Safe to re-run: if your session drops, just run it again - Terraform and the
#  cleanup steps continue from where they stopped.
# =============================================================================
set -uo pipefail

REGION="${AWS_REGION:-ap-south-1}"
REPO_URL="https://github.com/Guhan-D/aws-three-tier-architecture.git"
WORKDIR="${HOME}/aws-three-tier-architecture"
CONSOLE_VPC_NAME="three-tier-vpc"
LOG="${HOME}/three-tier-deploy.log"
export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"

# ----------------------------------------------------------------- helpers
c_red=$'\e[31m'; c_grn=$'\e[32m'; c_ylw=$'\e[33m'; c_blu=$'\e[36m'; c_b=$'\e[1m'; c_0=$'\e[0m'
info()  { echo "${c_blu}==>${c_0} $*" | tee -a "$LOG"; }
ok()    { echo "${c_grn}✔${c_0}  $*"  | tee -a "$LOG"; }
warn()  { echo "${c_ylw}!${c_0}  $*"  | tee -a "$LOG"; }
die()   { echo "${c_red}✘  $*${c_0}"  | tee -a "$LOG"; exit 1; }
hr()    { echo "------------------------------------------------------------------"; }

confirm_yes() {   # require typing "yes" for anything destructive / billable
  local reply; echo; read -rp "${c_b}$1 Type 'yes' to continue: ${c_0}" reply
  [[ "$reply" == "yes" ]]
}

retry() {         # retry <tries> <sleep> <command...>
  local n=$1 s=$2; shift 2
  for ((i = 1; i <= n; i++)); do "$@" >/dev/null 2>&1 && return 0; sleep "$s"; done
  return 1
}

# ----------------------------------------------------------------- 1. tools
install_tools() {
  info "Checking tools"
  if ! command -v git >/dev/null; then
    (sudo yum -y -q install git || sudo apt-get install -y -qq git) >/dev/null 2>&1 || die "Could not install git"
  fi
  if ! command -v terraform >/dev/null; then
    info "Installing Terraform (official HashiCorp package)"
    if command -v yum >/dev/null; then
      sudo yum install -y -q yum-utils >/dev/null 2>&1
      sudo yum-config-manager --add-repo https://rpm.releases.hashicorp.com/AmazonLinux/hashicorp.repo >/dev/null 2>&1
      sudo yum -y -q install terraform >/dev/null 2>&1
    elif command -v apt-get >/dev/null; then
      sudo apt-get update -qq && sudo apt-get install -y -qq gnupg curl lsb-release >/dev/null
      curl -fsSL https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor -o /usr/share/keyrings/hashicorp.gpg
      echo "deb [signed-by=/usr/share/keyrings/hashicorp.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main" |
        sudo tee /etc/apt/sources.list.d/hashicorp.list >/dev/null
      sudo apt-get update -qq && sudo apt-get install -y -qq terraform >/dev/null
    elif command -v brew >/dev/null; then
      brew tap hashicorp/tap && brew install hashicorp/tap/terraform
    fi
    command -v terraform >/dev/null || die "Terraform install failed - install it manually and re-run"
  fi
  command -v aws >/dev/null || die "AWS CLI not found. Run this script in AWS CloudShell, or install the AWS CLI."
  ok "terraform $(terraform version | head -1 | awk '{print $2}'), git, aws cli ready"
}

# ----------------------------------------------------------------- 2. aws login
check_aws() {
  info "Checking AWS login"
  local id
  id=$(aws sts get-caller-identity --query '[Account,Arn]' --output text 2>/dev/null) ||
    die "Not logged in to AWS. Use CloudShell, or run 'aws configure' first."
  ok "Account $(echo "$id" | awk '{print $1}')  |  $(echo "$id" | awk '{print $2}' | sed 's#.*/##')  |  region $REGION"
}

# ----------------------------------------------------------------- 3. code
get_code() {
  local here; here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  if [[ -d "$here/terraform" ]]; then
    WORKDIR="$here"
  elif [[ -d "$WORKDIR/.git" ]]; then
    info "Updating project in $WORKDIR"
    git -C "$WORKDIR" pull -q --ff-only || warn "Could not update - using existing copy"
  else
    info "Cloning project into $WORKDIR"
    git clone -q "$REPO_URL" "$WORKDIR" || die "git clone failed"
  fi
  TF_DIR="$WORKDIR/terraform"
  ( cd "$TF_DIR" && terraform init -input=false -no-color >/dev/null ) || die "terraform init failed (see: cd $TF_DIR && terraform init)"
  ok "Code ready in $TF_DIR"
}

# ----------------------------------------------------------------- state detection
console_vpc_id() {   # VPC named three-tier-vpc that is NOT managed by Terraform
  local v
  for v in $(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=$CONSOLE_VPC_NAME" --query 'Vpcs[].VpcId' --output text 2>/dev/null); do
    [[ "$(aws ec2 describe-vpcs --vpc-ids "$v" --query "Vpcs[0].Tags[?Key=='ManagedBy'].Value | [0]" --output text)" != "Terraform" ]] && { echo "$v"; return; }
  done
}
tf_resource_count() { ( cd "$TF_DIR" && terraform state list 2>/dev/null | wc -l ); }
tf_app_url()        { ( cd "$TF_DIR" && terraform output -raw app_url 2>/dev/null ); }

show_status() {
  hr; echo "${c_b}Current state in $REGION${c_0}"
  local cv tfc; cv=$(console_vpc_id); tfc=$(tf_resource_count)
  if [[ -n "$cv" ]]; then echo "  Console-built stack : ${c_ylw}PRESENT${c_0} ($cv)"; else echo "  Console-built stack : none"; fi
  if [[ "${tfc:-0}" -gt 0 ]]; then
    echo "  Terraform stack     : ${c_grn}PRESENT${c_0} ($tfc resources)"
    echo "  App URL             : $(tf_app_url)"
  else
    echo "  Terraform stack     : none"
  fi
  hr
}

# ----------------------------------------------------------------- password
ask_db_password() {
  [[ -n "${TF_VAR_db_password:-}" ]] && return
  echo "Choose the RDS MySQL master password."
  echo "  8-41 chars; letters, digits and  ! # % ^ * _ + = . , : -   only (no quotes, @, \$, / or spaces)"
  local p1 p2 PW_RE='^[A-Za-z0-9!#%^*_+=.,:-]{8,41}$'
  while true; do
    read -rsp "  Password: " p1; echo
    read -rsp "  Confirm : " p2; echo
    [[ "$p1" != "$p2" ]] && { warn "Passwords don't match"; continue; }
    [[ "$p1" =~ $PW_RE ]] || { warn "Invalid characters or length"; continue; }
    break
  done
  export TF_VAR_db_password="$p1"
}

# ----------------------------------------------------------------- terraform actions
tf_plan() {
  ask_db_password
  info "terraform plan (preview only - creates nothing)"
  ( cd "$TF_DIR" && terraform plan -input=false -no-color -out=tfplan | tee -a "$LOG" | grep -E '^Plan:|Error|will be created' | tail -60 )
}

tf_apply() {
  ask_db_password
  info "Planning"
  ( cd "$TF_DIR" && terraform plan -input=false -no-color -out=tfplan >>"$LOG" 2>&1 ) || die "Plan failed - see $LOG"
  ( cd "$TF_DIR" && terraform show -no-color tfplan | grep -E '^Plan:' )
  confirm_yes "This creates billable AWS resources (NAT Gateway, 2 ALBs, RDS, EC2) - about 10-15 min." || { warn "Cancelled"; return; }
  info "terraform apply - grab a coffee (RDS + NAT take the longest)"
  ( cd "$TF_DIR" && terraform apply -input=false -no-color tfplan 2>&1 | tee -a "$LOG" |
      grep --line-buffered -E 'Creation complete|Apply complete|Error' )
  [[ "$(tf_resource_count)" -ge 50 ]] || die "Apply did not finish - re-run the script and choose Create again (it resumes). Log: $LOG"
  ok "Infrastructure created"
  test_app
}

tf_destroy() {
  [[ "$(tf_resource_count)" -gt 0 ]] || { warn "No Terraform stack to delete"; return; }
  export TF_VAR_db_password="${TF_VAR_db_password:-placeholder-for-destroy}"
  ( cd "$TF_DIR" && terraform plan -destroy -input=false -no-color | grep -E '^Plan:' )
  confirm_yes "PERMANENTLY delete the Terraform stack (including the RDS database and its data)?" || { warn "Cancelled"; return; }
  info "terraform destroy (about 10 min)"
  ( cd "$TF_DIR" && terraform destroy -auto-approve -input=false -no-color 2>&1 | tee -a "$LOG" |
      grep --line-buffered -E 'Destruction complete|Destroy complete|Error' )
  [[ "$(tf_resource_count)" -eq 0 ]] && ok "Terraform stack deleted" || warn "Some resources remain - run Delete again"
}

# ----------------------------------------------------------------- post-deployment tests
RESULTS=()
record() {  # record <PASS|FAIL|WARN> <check> <detail>
  RESULTS+=("$1|$2|$3")
  case "$1" in PASS) ok "$2 - $3" ;; FAIL) echo "${c_red}✘${c_0}  $2 - $3" | tee -a "$LOG" ;; *) warn "$2 - $3" ;; esac
}
tf_out() { ( cd "$TF_DIR" && terraform output -raw "$1" 2>/dev/null ); }
tf_out_list_item() { ( cd "$TF_DIR" && terraform output -json "$1" 2>/dev/null ) | python3 -c "import json,sys;print(json.load(sys.stdin)[$2])" 2>/dev/null; }

# Run a script on a private instance over the EC2 Instance Connect Endpoint (no keys, no bastion):
# a throw-away SSH key is pushed for 60s, a tunnel is opened, the script runs, everything is cleaned up.
remote_run() {  # remote_run <instance-id> <script-on-stdin>
  local iid=$1 eice key port tp out
  eice=$(tf_out eice_id)
  key=$(mktemp -u /tmp/tt_key.XXXX); ssh-keygen -q -t ed25519 -N '' -f "$key" || return 1
  aws ec2-instance-connect send-ssh-public-key --instance-id "$iid" --instance-os-user ubuntu \
      --ssh-public-key "file://$key.pub" >/dev/null || { rm -f "$key" "$key.pub"; return 1; }
  port=$((20000 + RANDOM % 20000))
  aws ec2-instance-connect open-tunnel --instance-id "$iid" --instance-connect-endpoint-id "$eice" \
      --local-port "$port" >/tmp/tt_tunnel.log 2>&1 &
  tp=$!
  for _ in $(seq 1 20); do grep -q "Listening" /tmp/tt_tunnel.log 2>/dev/null && break; sleep 1; done
  out=$(ssh -q -i "$key" -p "$port" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
            -o ConnectTimeout=20 ubuntu@127.0.0.1 'sudo bash -s' 2>&1)
  kill "$tp" 2>/dev/null; wait "$tp" 2>/dev/null; rm -f "$key" "$key.pub"
  echo "$out"
}

test_app() {
  RESULTS=()
  local url; url=$(tf_app_url)
  [[ -n "$url" ]] || { warn "No Terraform stack found - nothing to test"; return; }
  hr; echo "${c_b}  Post-deployment tests for $url${c_0}"; hr

  # 1. Load balancer target health
  info "1. Load balancer target health"
  local tg arn total healthy
  for tg in web-tg app-tg; do
    arn=$(aws elbv2 describe-target-groups --names "$tg" --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null)
    for _ in $(seq 1 30); do
      total=$(aws elbv2 describe-target-health --target-group-arn "$arn" --query 'length(TargetHealthDescriptions)' --output text 2>/dev/null)
      healthy=$(aws elbv2 describe-target-health --target-group-arn "$arn" --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text 2>/dev/null)
      [[ "$total" -gt 0 && "$healthy" == "$total" ]] && break; printf '.'; sleep 10
    done
    if [[ "${total:-0}" -gt 0 && "$healthy" == "$total" ]]; then record PASS "Targets $tg" "$healthy/$total healthy"
    else record FAIL "Targets $tg" "${healthy:-0}/${total:-0} healthy"; fi
  done

  # 2. Auto Scaling group
  info "2. Auto Scaling group"
  local asg; asg=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names web-asg \
    --query 'AutoScalingGroups[0].[MinSize,DesiredCapacity,MaxSize,length(Instances[?LifecycleState==`InService`])]' --output text 2>/dev/null)
  read -r amin ades amax ains <<<"$asg"
  if [[ -n "$asg" && "$ains" == "$ades" ]]; then record PASS "Auto Scaling web-asg" "$ains/$ades in service (min $amin, max $amax)"
  else record FAIL "Auto Scaling web-asg" "${ains:-0}/${ades:-?} in service"; fi
  local pol; pol=$(aws autoscaling describe-policies --auto-scaling-group-name web-asg --query 'ScalingPolicies[0].TargetTrackingConfiguration.TargetValue' --output text 2>/dev/null)
  [[ "$pol" != "None" && -n "$pol" ]] && record PASS "Scaling policy" "target CPU ${pol}%" || record FAIL "Scaling policy" "not found"

  # 3. Web page through the public ALB
  info "3. Web page via public ALB"
  local code=""
  for _ in $(seq 1 40); do
    code=$(curl -s -o /tmp/tt_page.html -w '%{http_code}' --max-time 5 "$url/" || true)
    [[ "$code" == "200" ]] && grep -qi "feedback" /tmp/tt_page.html && break; printf '.'; sleep 10
  done
  [[ "$code" == "200" ]] && record PASS "Web page" "HTTP 200, Feedback Form served" || record FAIL "Web page" "HTTP ${code:-none}"

  # 4. API through Nginx -> internal ALB -> Flask -> RDS, with a unique marker
  info "4. Submit feedback through the API"
  local marker res
  marker="posttest$(date +%s)"
  for _ in $(seq 1 30); do
    res=$(curl -s --max-time 8 -X POST "$url/api/submit" -H 'Content-Type: application/json' \
      -d "{\"name\":\"Post Test\",\"email\":\"post@test.local\",\"feedback\":\"$marker\"}" || true)
    [[ "$res" == *"successfully"* ]] && break; printf '.'; sleep 10
  done
  [[ "$res" == *"successfully"* ]] && record PASS "API submit" "$res" || record FAIL "API submit" "${res:-no response}"

  # 5-7. Checks that run inside the private network (via EC2 Instance Connect Endpoint)
  local app_id app2_ip web_id rds ialb
  app_id=$(tf_out_list_item app_instance_ids 0)
  rds=$(tf_out rds_endpoint); ialb=$(tf_out internal_alb_dns)
  app2_ip=$(aws ec2 describe-instances --instance-ids "$(tf_out_list_item app_instance_ids 1)" --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text 2>/dev/null)
  web_id=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names web-asg --query 'AutoScalingGroups[0].Instances[0].InstanceId' --output text 2>/dev/null)

  info "5. Data stored in RDS (query from app server $app_id)"
  local dbout
  dbout=$(sed "s/__MARKER__/$marker/" <<'REMOTE' | remote_run "$app_id"
set -a; . /etc/flask.env; export MYSQL_PWD="$DB_PASSWORD"
echo "FOUND=$(mysql -h "$DB_HOST" -u "$DB_USER" "$DB_NAME" -N -e "SELECT COUNT(*) FROM feedback WHERE feedback='__MARKER__'")"
mysql -h "$DB_HOST" -u "$DB_USER" "$DB_NAME" -t -e "SELECT COUNT(*) AS total_rows FROM feedback; SELECT id,name,email,feedback,created FROM feedback ORDER BY id DESC LIMIT 5;"
echo "FLASK=$(systemctl is-active flask)"
echo "NAT=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 https://pypi.org/simple/)"
REMOTE
)
  if grep -q "FOUND=1" <<<"$dbout"; then
    record PASS "Data in RDS" "submitted row '$marker' found in feedbackdb.feedback"
    sed -n '/^+/,/^+/p;/^|/p' <<<"$dbout" | tee -a "$LOG"
  else record FAIL "Data in RDS" "row not found (output: $(head -c 200 <<<"$dbout"))"; fi
  grep -q "FLASK=active" <<<"$dbout" && record PASS "Flask service" "active on app server" || record FAIL "Flask service" "not active"
  grep -qE "NAT=(200|301|302)" <<<"$dbout" && record PASS "NAT Gateway" "private app server reaches the internet" || record FAIL "NAT Gateway" "no outbound internet from app tier"

  info "6. Security - from web server $web_id (should only reach the internal ALB)"
  local secout
  secout=$(sed -e "s/__RDS__/$rds/" -e "s/__APP__/$app2_ip/" -e "s/__IALB__/$ialb/" <<'REMOTE' | remote_run "$web_id"
t() { timeout 5 bash -c "</dev/tcp/$1/$2" 2>/dev/null && echo "$3=OPEN" || echo "$3=BLOCKED"; }
t __RDS__ 3306 RDS
t __APP__ 5000 APP
echo "IALB=$(curl -s --max-time 5 http://__IALB__/)"
REMOTE
)
  grep -q "RDS=BLOCKED" <<<"$secout" && record PASS "Security web->RDS:3306" "blocked (only app-sg allowed)" || record FAIL "Security web->RDS:3306" "NOT blocked: $secout"
  grep -q "APP=BLOCKED" <<<"$secout" && record PASS "Security web->Flask:5000" "blocked (only internal ALB allowed)" || record FAIL "Security web->Flask:5000" "NOT blocked"
  grep -q "Flask is running" <<<"$secout" && record PASS "Web->internal ALB" "allowed, Flask answers" || record FAIL "Web->internal ALB" "no answer"

  info "7. Database is private"
  local pub; pub=$(aws rds describe-db-instances --db-instance-identifier three-tier-mysql --query 'DBInstances[0].PubliclyAccessible' --output text 2>/dev/null)
  [[ "$pub" == "False" ]] && record PASS "RDS public access" "disabled" || record FAIL "RDS public access" "$pub"

  # Summary
  local p=0 f=0 r
  hr; printf "${c_b}%-6s %-28s %s${c_0}\n" "RESULT" "CHECK" "DETAIL"
  for r in "${RESULTS[@]}"; do
    IFS='|' read -r s n d <<<"$r"
    [[ "$s" == PASS ]] && { p=$((p+1)); col=$c_grn; } || { f=$((f+1)); col=$c_red; }
    printf "%s%-6s%s %-28s %s\n" "$col" "$s" "$c_0" "$n" "${d:0:90}"
  done | tee -a "$LOG"
  for r in "${RESULTS[@]}"; do [[ "${r%%|*}" == PASS ]] && p=$((p+1)) || f=$((f+1)); done
  hr
  if [[ $f -eq 0 ]]; then echo "${c_grn}${c_b}  ALL $p CHECKS PASSED${c_0}"; else echo "${c_red}${c_b}  $f CHECK(S) FAILED${c_0} - $p passed (servers may still be booting; re-run option 5 in a few minutes)"; fi
  echo "${c_b}  App URL: $url${c_0}"; hr
}

# ----------------------------------------------------------------- delete console-built stack
delete_console_stack() {
  local VPC; VPC=$(console_vpc_id)
  [[ -n "$VPC" ]] || { ok "No console-built stack found"; return 0; }
  echo "Found console-built VPC ${c_b}$VPC${c_0} ($CONSOLE_VPC_NAME). Everything inside it will be deleted:"
  echo "  Auto Scaling group, launch template web-lt, both ALBs + target groups, all EC2 instances,"
  echo "  Instance Connect Endpoint, RDS database (no snapshot), NAT Gateway + Elastic IP, IGW,"
  echo "  subnets, route tables, security groups and the VPC."
  confirm_yes "PERMANENTLY delete the console-built stack? The old ALB URL will stop working." || { warn "Cancelled"; return 1; }

  local subnets; subnets=$(aws ec2 describe-subnets --filters Name=vpc-id,Values="$VPC" --query 'Subnets[].SubnetId' --output text)

  info "Auto Scaling groups"
  for asg in $(aws autoscaling describe-auto-scaling-groups --query 'AutoScalingGroups[].[AutoScalingGroupName,VPCZoneIdentifier]' --output text |
               awk -v s="$subnets" '{split(s,a," "); for(i in a) if(index($2,a[i])) {print $1; break}}'); do
    aws autoscaling delete-auto-scaling-group --auto-scaling-group-name "$asg" --force-delete
    for i in $(seq 1 60); do
      [[ "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$asg" --query 'length(AutoScalingGroups)' --output text)" == "0" ]] && break
      sleep 10
    done; ok "  deleted ASG $asg"
  done
  aws ec2 delete-launch-template --launch-template-name web-lt >/dev/null 2>&1 && ok "  deleted launch template web-lt"

  info "Load balancers and target groups"
  local lbs; lbs=$(aws elbv2 describe-load-balancers --query "LoadBalancers[?VpcId=='$VPC'].LoadBalancerArn" --output text)
  for lb in $lbs; do aws elbv2 delete-load-balancer --load-balancer-arn "$lb"; done
  [[ -n "$lbs" ]] && aws elbv2 wait load-balancers-deleted --load-balancer-arns $lbs && ok "  ALBs deleted"
  for tg in $(aws elbv2 describe-target-groups --query "TargetGroups[?VpcId=='$VPC'].TargetGroupArn" --output text); do
    retry 12 10 aws elbv2 delete-target-group --target-group-arn "$tg" && ok "  deleted $(basename "$(dirname "$tg")")"
  done

  info "EC2 instances"
  local ids; ids=$(aws ec2 describe-instances --filters Name=vpc-id,Values="$VPC" Name=instance-state-name,Values=pending,running,stopping,stopped \
                   --query 'Reservations[].Instances[].InstanceId' --output text)
  if [[ -n "$ids" ]]; then aws ec2 terminate-instances --instance-ids $ids >/dev/null; aws ec2 wait instance-terminated --instance-ids $ids; ok "  terminated $ids"; fi

  info "EC2 Instance Connect Endpoint"
  for e in $(aws ec2 describe-instance-connect-endpoints --filters Name=vpc-id,Values="$VPC" --query "InstanceConnectEndpoints[?State!='delete-complete'].InstanceConnectEndpointId" --output text 2>/dev/null); do
    aws ec2 delete-instance-connect-endpoint --instance-connect-endpoint-id "$e" >/dev/null
    for i in $(seq 1 30); do
      [[ "$(aws ec2 describe-instance-connect-endpoints --instance-connect-endpoint-ids "$e" --query 'InstanceConnectEndpoints[0].State' --output text 2>/dev/null)" =~ delete-complete|None|^$ ]] && break; sleep 10
    done; ok "  deleted $e"
  done

  info "RDS (this is the slow part, ~5-10 min)"
  for db in $(aws rds describe-db-instances --query "DBInstances[?DBSubnetGroup.VpcId=='$VPC'].DBInstanceIdentifier" --output text); do
    aws rds modify-db-instance --db-instance-identifier "$db" --no-deletion-protection --apply-immediately >/dev/null 2>&1
    aws rds delete-db-instance --db-instance-identifier "$db" --skip-final-snapshot --delete-automated-backups >/dev/null 2>&1
    aws rds wait db-instance-deleted --db-instance-identifier "$db" && ok "  deleted RDS $db"
  done
  for g in $(aws rds describe-db-subnet-groups --query "DBSubnetGroups[?VpcId=='$VPC'].DBSubnetGroupName" --output text); do
    aws rds delete-db-subnet-group --db-subnet-group-name "$g" && ok "  deleted DB subnet group $g"
  done

  info "NAT Gateway and Elastic IP"
  local eips="" nats
  nats=$(aws ec2 describe-nat-gateways --filter Name=vpc-id,Values="$VPC" Name=state,Values=pending,available --query 'NatGateways[].NatGatewayId' --output text)
  for n in $nats; do
    eips+=" $(aws ec2 describe-nat-gateways --nat-gateway-ids "$n" --query 'NatGateways[0].NatGatewayAddresses[].AllocationId' --output text)"
    aws ec2 delete-nat-gateway --nat-gateway-id "$n" >/dev/null
  done
  for n in $nats; do
    for i in $(seq 1 40); do
      [[ "$(aws ec2 describe-nat-gateways --nat-gateway-ids "$n" --query 'NatGateways[0].State' --output text)" == "deleted" ]] && break; sleep 10
    done; ok "  deleted $n"
  done
  for a in $eips; do retry 12 10 aws ec2 release-address --allocation-id "$a" && ok "  released $a"; done

  info "Internet Gateway"
  for igw in $(aws ec2 describe-internet-gateways --filters Name=attachment.vpc-id,Values="$VPC" --query 'InternetGateways[].InternetGatewayId' --output text); do
    retry 12 10 aws ec2 detach-internet-gateway --internet-gateway-id "$igw" --vpc-id "$VPC"
    aws ec2 delete-internet-gateway --internet-gateway-id "$igw" && ok "  deleted $igw"
  done

  info "Security group rules (break cross-references)"
  for sg in $(aws ec2 describe-security-groups --filters Name=vpc-id,Values="$VPC" --query "SecurityGroups[?GroupName!='default'].GroupId" --output text); do
    local rules; rules=$(aws ec2 describe-security-group-rules --filters Name=group-id,Values="$sg" --query 'SecurityGroupRules[?!IsEgress].SecurityGroupRuleId' --output text)
    [[ -n "$rules" ]] && aws ec2 revoke-security-group-ingress --group-id "$sg" --security-group-rule-ids $rules >/dev/null
  done

  info "Subnets (waiting for load balancer network interfaces to release)"
  for s in $subnets; do retry 30 10 aws ec2 delete-subnet --subnet-id "$s" && ok "  deleted $s" || warn "  could not delete $s yet"; done

  info "Route tables"
  for rt in $(aws ec2 describe-route-tables --filters Name=vpc-id,Values="$VPC" --query 'RouteTables[?!(Associations[?Main])].RouteTableId' --output text); do
    aws ec2 delete-route-table --route-table-id "$rt" && ok "  deleted $rt"
  done

  info "Security groups"
  for sg in $(aws ec2 describe-security-groups --filters Name=vpc-id,Values="$VPC" --query "SecurityGroups[?GroupName!='default'].GroupId" --output text); do
    retry 12 10 aws ec2 delete-security-group --group-id "$sg" && ok "  deleted $sg"
  done

  info "VPC"
  if retry 12 10 aws ec2 delete-vpc --vpc-id "$VPC"; then ok "Console-built stack fully deleted"
  else warn "VPC $VPC not deleted yet - something still uses it. Re-run option 3 in a few minutes."; return 1; fi
}

# ----------------------------------------------------------------- menu
main() {
  : >"$LOG"
  clear 2>/dev/null; hr
  echo "${c_b}  AWS 3-Tier Architecture - Terraform deploy script${c_0}   (log: $LOG)"; hr
  install_tools
  check_aws
  get_code
  while true; do
    show_status
    echo "  1) Create the stack with Terraform  (asks to delete the old console stack first if found)"
    echo "  2) Delete the Terraform stack       (terraform destroy)"
    echo "  3) Delete ONLY the old console-built stack"
    echo "  4) Plan only - preview, creates nothing"
    echo "  5) Run post-deployment tests     (targets, ASG, web, API, data in RDS, NAT, security)"
    echo "  6) Exit"
    read -rp "${c_b}Choose 1-6: ${c_0}" choice
    case "$choice" in
      1)
        if [[ -n "$(console_vpc_id)" ]]; then
          warn "A console-built stack exists. Its names (web-public-alb, web-tg, app-tg, web-asg, three-tier-mysql...) clash with Terraform's."
          read -rp "Delete the console-built stack first? (y/n): " d
          if [[ "$d" == "y" ]]; then delete_console_stack || continue
          else warn "Cannot create while the names clash - delete it first (option 3)."; continue; fi
        fi
        tf_apply ;;
      2) tf_destroy ;;
      3) delete_console_stack ;;
      4) tf_plan ;;
      5) test_app ;;
      6) ok "Bye"; exit 0 ;;
      *) warn "Choose 1-6" ;;
    esac
    echo; read -rp "Press Enter to return to the menu..." _
  done
}

main "$@"
