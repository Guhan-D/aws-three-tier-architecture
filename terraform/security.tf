# Security groups are chained by SG reference, not CIDR:
#   Internet -> alb-sg -> web-sg -> internal-alb-sg -> app-sg -> db-sg
# eice-sg is the EC2 Instance Connect Endpoint (browser SSH, no bastion).

resource "aws_security_group" "eice" {
  name        = "eice-sg"
  description = "EC2 Instance Connect Endpoint"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "eice-sg" }
}

resource "aws_security_group" "alb" {
  name        = "alb-sg"
  description = "Public ALB - HTTP from the internet"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "alb-sg" }
}

resource "aws_security_group" "web" {
  name        = "web-sg"
  description = "Web tier - HTTP from public ALB, SSH from EICE"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "web-sg" }
}

resource "aws_security_group" "internal_alb" {
  name        = "internal-alb-sg"
  description = "Internal ALB - HTTP from web tier only"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "internal-alb-sg" }
}

resource "aws_security_group" "app" {
  name        = "app-sg"
  description = "App tier - 5000 from internal ALB, SSH from EICE"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "app-sg" }
}

resource "aws_security_group" "db" {
  name        = "db-sg"
  description = "DB tier - MySQL from app tier only"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "db-sg" }
}

# ---------------------------------------------------------------- Ingress
resource "aws_vpc_security_group_ingress_rule" "alb_http" {
  security_group_id = aws_security_group.alb.id
  description       = "HTTP from anywhere"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

resource "aws_vpc_security_group_ingress_rule" "web_http" {
  security_group_id            = aws_security_group.web.id
  description                  = "HTTP from public ALB"
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
}

resource "aws_vpc_security_group_ingress_rule" "web_ssh" {
  security_group_id            = aws_security_group.web.id
  description                  = "SSH from EC2 Instance Connect Endpoint"
  referenced_security_group_id = aws_security_group.eice.id
  ip_protocol                  = "tcp"
  from_port                    = 22
  to_port                      = 22
}

resource "aws_vpc_security_group_ingress_rule" "internal_alb_http" {
  security_group_id            = aws_security_group.internal_alb.id
  description                  = "HTTP from web tier"
  referenced_security_group_id = aws_security_group.web.id
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
}

resource "aws_vpc_security_group_ingress_rule" "app_flask" {
  security_group_id            = aws_security_group.app.id
  description                  = "Flask from internal ALB"
  referenced_security_group_id = aws_security_group.internal_alb.id
  ip_protocol                  = "tcp"
  from_port                    = 5000
  to_port                      = 5000
}

resource "aws_vpc_security_group_ingress_rule" "app_ssh" {
  security_group_id            = aws_security_group.app.id
  description                  = "SSH from EC2 Instance Connect Endpoint"
  referenced_security_group_id = aws_security_group.eice.id
  ip_protocol                  = "tcp"
  from_port                    = 22
  to_port                      = 22
}

resource "aws_vpc_security_group_ingress_rule" "db_mysql" {
  security_group_id            = aws_security_group.db.id
  description                  = "MySQL from app tier"
  referenced_security_group_id = aws_security_group.app.id
  ip_protocol                  = "tcp"
  from_port                    = 3306
  to_port                      = 3306
}

# ---------------------------------------------------------------- Egress
# Console-created SGs allow all outbound by default; Terraform does not, so add it.
resource "aws_vpc_security_group_egress_rule" "all" {
  for_each = {
    eice         = aws_security_group.eice.id
    alb          = aws_security_group.alb.id
    web          = aws_security_group.web.id
    internal_alb = aws_security_group.internal_alb.id
    app          = aws_security_group.app.id
    db           = aws_security_group.db.id
  }

  security_group_id = each.value
  description       = "All outbound"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# ---------------------------------------------------------------- EICE
resource "aws_ec2_instance_connect_endpoint" "eice" {
  subnet_id          = aws_subnet.app[0].id
  security_group_ids = [aws_security_group.eice.id]
  preserve_client_ip = false

  tags = { Name = "${var.project_name}-eice" }
}
