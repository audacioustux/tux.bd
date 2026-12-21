# The host can attach its disk, but cannot create or expire backups.
resource "aws_iam_role" "backup" {
  name = "n9-workspace-backup"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "dlm.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = { "aws:SourceAccount" = var.account_id }
        ArnLike      = { "aws:SourceArn" = "arn:aws:dlm:eu-north-1:${var.account_id}:policy/*" }
      }
    }]
  })
}

locals {
  snapshots = "arn:aws:ec2:eu-north-1::snapshot/*"
  schedule  = "n9-workspace-daily"
}

resource "aws_iam_role_policy" "backup" {
  name = "snapshot-n9-data"
  role = aws_iam_role.backup.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["ec2:DescribeVolumes", "ec2:DescribeSnapshots", "ec2:DescribeInstances"]
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = "ec2:CreateSnapshot"
        Resource = [aws_ebs_volume.data.arn, local.snapshots]
      },
      {
        Effect    = "Allow"
        Action    = "ec2:CreateTags"
        Resource  = local.snapshots
        Condition = { StringEquals = { "ec2:CreateAction" = "CreateSnapshot" } }
      },
      {
        Effect   = "Allow"
        Action   = "ec2:DeleteSnapshot"
        Resource = local.snapshots
        Condition = {
          ArnEquals    = { "ec2:ParentVolume" = aws_ebs_volume.data.arn }
          StringEquals = { "aws:ResourceTag/aws:dlm:lifecycle-schedule-name" = local.schedule }
        }
      }
    ]
  })
}

resource "aws_dlm_lifecycle_policy" "workspace" {
  depends_on         = [aws_iam_role_policy.backup]
  description        = "Daily snapshots of the encrypted n9 workspace"
  execution_role_arn = aws_iam_role.backup.arn
  state              = "ENABLED"

  policy_details {
    resource_types = ["VOLUME"]
    # DLM matches ANY target tag. The provider's tux.bd tag also covers root disks.
    target_tags = { Name = aws_ebs_volume.data.tags["Name"] }

    schedule {
      name      = local.schedule
      copy_tags = false
      create_rule {
        interval      = 24
        interval_unit = "HOURS"
        times         = ["20:00"]
      }
      retain_rule { count = 7 }
    }
  }
}
