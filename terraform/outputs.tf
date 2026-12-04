output "app_url" {
  description = "Open this in a browser to use the feedback form"
  value       = "http://${aws_lb.public.dns_name}"
}

output "internal_alb_dns" {
  description = "Internal ALB DNS (Nginx proxies /api/ here)"
  value       = aws_lb.internal.dns_name
}

output "rds_endpoint" {
  description = "RDS MySQL endpoint (private)"
  value       = aws_db_instance.mysql.address
}

output "app_instance_ids" {
  description = "Flask app servers (connect via EC2 Instance Connect Endpoint)"
  value       = aws_instance.app[*].id
}

output "eice_id" {
  description = "EC2 Instance Connect Endpoint ID"
  value       = aws_ec2_instance_connect_endpoint.eice.id
}

output "nat_public_ip" {
  description = "Elastic IP used by the NAT Gateway for outbound app-tier traffic"
  value       = aws_eip.nat.public_ip
}
