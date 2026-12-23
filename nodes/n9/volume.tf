resource "aws_ebs_volume" "data" {
  availability_zone = data.aws_subnet.n9.availability_zone
  type              = "gp3"
  size              = 192
  encrypted         = true
  tags              = { Name = "n9-data" }

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_iam_role" "n9" {
  name = "n9"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "ec2.amazonaws.com" }, Action = "sts:AssumeRole" }]
  })
}

# AttachVolume authorizes the volume and the target instance separately.
resource "aws_iam_role_policy" "attach" {
  name = "attach-n9-data"
  role = aws_iam_role.n9.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "ec2:AttachVolume", Resource = aws_ebs_volume.data.arn },
      {
        Effect    = "Allow"
        Action    = "ec2:AttachVolume"
        Resource  = "arn:aws:ec2:eu-north-1:${var.account_id}:instance/*"
        Condition = { StringEquals = { "aws:ResourceTag/tux.bd" = "nodes/n9", "aws:ResourceTag/Name" = "n9" } }
      }
    ]
  })
}

resource "aws_iam_instance_profile" "n9" {
  name = "n9"
  role = aws_iam_role.n9.name
}
