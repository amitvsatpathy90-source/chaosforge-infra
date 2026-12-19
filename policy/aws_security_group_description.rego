# AWS EC2 security-group description guard.
#
# Terraform validates the attribute type and provider schema, but AWS applies
# additional character-set and length constraints when creating the resource.
# This policy catches those invalid values during offline CI validation.
#
# Run against combined Terraform HCL:
#   conftest test --parser hcl2 --combine \
#     --policy policy/aws_security_group_description.rego <root>/*.tf
#
# Scope: aws_security_group.description only. This does not validate every
# AWS resource attribute or guarantee that an AWS API operation will succeed.

package main

import future.keywords.contains
import future.keywords.if
import future.keywords.in

# EC2 accepts a non-empty description of at most 255 characters using
# its documented ASCII character set. In particular, apostrophes are invalid.
valid_description(description) if {
    is_string(description)
    count(description) > 0
    count(description) <= 255
    regex.match("^[A-Za-z0-9 ._:/()#,@\\[\\]+=&;{}!$*-]+$", description)
}

deny contains msg if {
    some f in input
    resources := object.get(object.get(f.contents, "resource", {}), "aws_security_group", {})
    some name, instances in resources
    some body in instances

    # An omitted description is valid: the AWS provider supplies its default.
    description := object.get(body, "description", null)
    description != null
    not valid_description(description)

    msg := sprintf(
        "AWS API constraint: aws_security_group.%s description must be 1-255 characters and use only EC2-permitted characters.",
        [name]
    )
}
