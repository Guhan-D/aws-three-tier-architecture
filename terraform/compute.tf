data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = [var.ubuntu_ami_name_filter]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

# ================================================================ App tier
# Fixed Flask servers in the private app subnets (one per AZ by default).
resource "aws_instance" "app" {
  count                  = var.app_instance_count
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.app[count.index % length(aws_subnet.app)].id
  vpc_security_group_ids = [aws_security_group.app.id]

  metadata_options {
    http_tokens = "required" # IMDSv2 only
  }

  user_data = templatefile("${path.module}/templates/app_user_data.sh.tftpl", {
    app_py      = file("${path.module}/../app/app.py")
    db_host     = aws_db_instance.mysql.address
    db_user     = var.db_username
    db_password = var.db_password
    db_name     = var.db_name
  })
  user_data_replace_on_change = true

  # NAT must exist before boot so apt/pip can reach the internet
  depends_on = [aws_route_table_association.app]

  tags = { Name = "app-server-${count.index + 1}" }
}

resource "aws_lb_target_group_attachment" "app" {
  count            = var.app_instance_count
  target_group_arn = aws_lb_target_group.app.arn
  target_id        = aws_instance.app[count.index].id
  port             = 5000
}

# ================================================================ Web tier
# Launch template + Auto Scaling group (bonus task)
resource "aws_launch_template" "web" {
  name_prefix   = "web-lt-"
  description   = "Web tier - Ubuntu + Nginx reverse proxy to internal ALB"
  image_id      = data.aws_ami.ubuntu.id
  instance_type = var.instance_type

  vpc_security_group_ids = [aws_security_group.web.id]

  metadata_options {
    http_tokens = "required"
  }

  user_data = base64encode(templatefile("${path.module}/templates/web_user_data.sh.tftpl", {
    index_html = file("${path.module}/../app/index.html")
    nginx_conf = replace(
      file("${path.module}/../app/nginx.conf"),
      "internal-private-Loadbalancer-DNS",
      aws_lb.internal.dns_name
    )
  }))

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "web-asg-instance", Tier = "web" }
  }
}

resource "aws_autoscaling_group" "web" {
  name                      = "web-asg"
  vpc_zone_identifier       = aws_subnet.public[*].id
  min_size                  = var.web_asg_min
  desired_capacity          = var.web_asg_desired
  max_size                  = var.web_asg_max
  health_check_type         = "ELB"
  health_check_grace_period = 300
  target_group_arns         = [aws_lb_target_group.web.arn]

  launch_template {
    id      = aws_launch_template.web.id
    version = "$Latest"
  }

  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 50
    }
  }

  tag {
    key                 = "Name"
    value               = "web-asg-instance"
    propagate_at_launch = true
  }
}

resource "aws_autoscaling_policy" "web_cpu" {
  name                   = "web-cpu-target-${var.web_cpu_target}"
  autoscaling_group_name = aws_autoscaling_group.web.name
  policy_type            = "TargetTrackingScaling"

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }
    target_value = var.web_cpu_target
  }
}
