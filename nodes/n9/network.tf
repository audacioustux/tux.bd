data "aws_subnet" "n9" {
  availability_zone = "eu-north-1c"
  default_for_az    = true
}

resource "aws_security_group" "n9" {
  name   = "n9"
  vpc_id = data.aws_subnet.n9.vpc_id
}

resource "aws_vpc_security_group_egress_rule" "out" {
  security_group_id = aws_security_group.n9.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "ssh" {
  security_group_id            = aws_security_group.n9.id
  ip_protocol                  = "tcp"
  from_port                    = 22
  to_port                      = 22
  referenced_security_group_id = var.existing_endpoint == null ? aws_security_group.endpoint[0].id : var.existing_endpoint.security_group_id
}

# An existing endpoint and its rules stay entirely outside this state.
resource "aws_security_group" "endpoint" {
  count  = var.existing_endpoint == null ? 1 : 0
  name   = "n9-access"
  vpc_id = data.aws_subnet.n9.vpc_id
}

resource "aws_vpc_security_group_egress_rule" "ssh" {
  count                        = length(aws_security_group.endpoint)
  security_group_id            = aws_security_group.endpoint[count.index].id
  ip_protocol                  = "tcp"
  from_port                    = 22
  to_port                      = 22
  referenced_security_group_id = aws_security_group.n9.id
}

resource "aws_ec2_instance_connect_endpoint" "ssh" {
  count              = length(aws_security_group.endpoint)
  subnet_id          = data.aws_subnet.n9.id
  security_group_ids = [aws_security_group.endpoint[count.index].id]
  preserve_client_ip = false
  ip_address_type    = "ipv4"
}
