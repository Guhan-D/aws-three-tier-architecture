variable "aws_region" {
  description = "AWS region to deploy into"
  type        = string
  default     = "ap-south-1"
}

variable "project_name" {
  description = "Name prefix used for every resource"
  type        = string
  default     = "three-tier"
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC"
  type        = string
  default     = "10.0.0.0/16"
}

variable "public_subnet_cidrs" {
  description = "Public (web tier) subnets, one per AZ"
  type        = list(string)
  default     = ["10.0.1.0/24", "10.0.2.0/24"]
}

variable "app_subnet_cidrs" {
  description = "Private application tier subnets, one per AZ"
  type        = list(string)
  default     = ["10.0.3.0/24", "10.0.4.0/24"]
}

variable "db_subnet_cidrs" {
  description = "Private database tier subnets, one per AZ"
  type        = list(string)
  default     = ["10.0.5.0/24", "10.0.6.0/24"]
}

variable "instance_type" {
  description = "EC2 instance type for web and app tiers"
  type        = string
  default     = "t2.micro"
}

variable "ubuntu_ami_name_filter" {
  description = "Canonical AMI name pattern used to look up the latest Ubuntu image"
  type        = string
  default     = "ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"
}

variable "app_instance_count" {
  description = "Number of Flask application servers (spread across the app subnets)"
  type        = number
  default     = 2
}

variable "web_asg_min" {
  description = "Minimum web servers in the Auto Scaling group"
  type        = number
  default     = 1
}

variable "web_asg_desired" {
  description = "Desired web servers in the Auto Scaling group"
  type        = number
  default     = 2
}

variable "web_asg_max" {
  description = "Maximum web servers in the Auto Scaling group"
  type        = number
  default     = 4
}

variable "web_cpu_target" {
  description = "Target average CPU % for the web tier scaling policy"
  type        = number
  default     = 50
}

variable "db_instance_class" {
  description = "RDS instance class"
  type        = string
  default     = "db.t3.micro"
}

variable "db_engine_version" {
  description = "MySQL engine version (leave null for the AWS default)"
  type        = string
  default     = null
}

variable "db_name" {
  description = "Initial database name"
  type        = string
  default     = "feedbackdb"
}

variable "db_username" {
  description = "RDS master username"
  type        = string
  default     = "admin"
}

variable "db_password" {
  description = "RDS master password - supply via TF_VAR_db_password or terraform.tfvars (never commit it)"
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.db_password) >= 8
    error_message = "db_password must be at least 8 characters."
  }
}
