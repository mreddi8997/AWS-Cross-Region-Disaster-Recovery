locals {
  dr_region     = "ca-central-1"
  database_name = "petclinic_lab"
  app_port      = 8080

  dr_tags = {
    Project     = "petclinic"
    Environment = "DR"
    ManagedBy   = "Terraform"
  }

  database_address = one(data.aws_db_instance.restored[*].address)
  database_jdbc_url = local.database_address == null ? null : (
    "jdbc:postgresql://${local.database_address}/${local.database_name}?sslmode=verify-full&sslrootcert=/run/petclinic-db/rds-ca.pem"
  )
  application_secret_arn = one(concat(
    aws_secretsmanager_secret.application[*].arn,
    data.aws_secretsmanager_secret.existing_application[*].arn,
  ))
}

data "aws_caller_identity" "current" {}

data "aws_ec2_instance_type" "app" {
  instance_type = var.dr_instance_type
}

data "aws_ami" "dr" {
  most_recent = true
  owners      = [data.aws_caller_identity.current.account_id]

  filter {
    name   = "state"
    values = ["available"]
  }

  filter {
    name   = "architecture"
    values = data.aws_ec2_instance_type.app.supported_architectures
  }

  filter {
    name   = var.dr_ami_id == null ? "tag:BackupPolicy" : "image-id"
    values = [var.dr_ami_id == null ? "petclinic-daily-ami" : var.dr_ami_id]
  }

  dynamic "filter" {
    for_each = var.dr_ami_id == null ? ["DR"] : []

    content {
      name   = "tag:Environment"
      values = [filter.value]
    }
  }
}

module "security_groups" {
  source = "../modules/SG"

  vpc_id                = aws_vpc.dr.id
  alb_listener_port     = 80
  alb_https_enabled     = var.dr_alb_certificate_arn != null
  app_port              = local.app_port
  database_subnet_cidrs = values(aws_subnet.database)[*].cidr_block
}

resource "aws_db_subnet_group" "dr" {
  name       = "petclinic-dr-db"
  subnet_ids = values(aws_subnet.database)[*].id
}

resource "aws_security_group" "database" {
  name        = "petclinic-dr-database"
  description = "PostgreSQL access from the Petclinic recovery application tier"
  vpc_id      = aws_vpc.dr.id
}

resource "aws_vpc_security_group_ingress_rule" "postgres_from_app" {
  security_group_id            = aws_security_group.database.id
  referenced_security_group_id = module.security_groups.petclinic_sg
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

data "aws_db_instance" "restored" {
  count                  = var.dr_db_instance_identifier == null ? 0 : 1
  db_instance_identifier = var.dr_db_instance_identifier

  lifecycle {
    postcondition {
      condition = (
        self.engine == "postgres" &&
        self.port == 5432 &&
        !self.publicly_accessible &&
        self.db_subnet_group == aws_db_subnet_group.dr.name &&
        contains(self.vpc_security_groups, aws_security_group.database.id)
      )
      error_message = "Use the private Canada PostgreSQL restore in the Petclinic DR database subnet and security groups."
    }
  }
}

# Operators populate the secret after restoring and testing the database login.
resource "aws_secretsmanager_secret" "application" {
  count = var.dr_application_secret_arn == null ? 1 : 0
  name  = "petclinic-dr/database/application"
}

data "aws_secretsmanager_secret" "existing_application" {
  count = var.dr_application_secret_arn == null ? 0 : 1
  arn   = var.dr_application_secret_arn
}

module "alb" {
  source = "../modules/ALB"

  petclinic_alb_name    = "petclinic-dr-alb"
  vpc_id                = aws_vpc.dr.id
  subnet_ids            = values(aws_subnet.public)[*].id
  alb_security_group_id = module.security_groups.alb_security_group_id
  alb_target_group_name = "petclinic-dr-tg"
  alb_target_group_port = local.app_port
  alb_health_check_path = "/vets.html"
  certificate_arn       = var.dr_alb_certificate_arn

  depends_on = [aws_route_table_association.public]
}

module "asg" {
  source = "../modules/ASG"

  aws_account_id                      = data.aws_caller_identity.current.account_id
  ami_id                              = data.aws_ami.dr.id
  instance_type                       = var.dr_instance_type
  asg_name                            = "petclinic-dr-asg"
  instance_tags                       = merge(local.dr_tags, { Name = "petclinic-dr-app" })
  use_default_launch_template_version = true
  petclinic_sg                        = module.security_groups.petclinic_sg
  subnet_ids                          = values(aws_subnet.app)[*].id
  target_group_arns                   = [module.alb.target_group_arn]
  min_size                            = 0
  desired_capacity                    = var.dr_desired_capacity
  max_size                            = var.dr_max_size
  aws_region                          = local.dr_region
  database_secret_arn                 = local.application_secret_arn
  database_secret_kms_key_arn         = var.dr_application_secret_kms_key_arn
  database_jdbc_url                   = local.database_jdbc_url

  depends_on = [aws_route_table_association.app, aws_vpc_security_group_ingress_rule.postgres_from_app]
}
