package main_test

import rego.v1
import data.main

# Build input in the same combined-HCL structure consumed by the policy.
security_group_input(description) := [{
    "contents": {
        "resource": {
            "aws_security_group": {
                "example": [{
                    "description": description
                }]
            }
        }
    }
}]

# Regression: an apostrophe passes Terraform string validation but AWS rejects it.
test_rejects_apostrophe if {
    msgs := main.deny with input as security_group_input("CloudFront's prefix list")
    count(msgs) == 1
}

# AWS-permitted punctuation must not produce a false positive.
test_accepts_permitted_characters if {
    msgs := main.deny with input as security_group_input("Internal ALB ._-/()#,@[]+=&;{}!$*")
    count(msgs) == 0
}

# An explicitly empty description is invalid.
test_rejects_empty_description if {
    msgs := main.deny with input as security_group_input("")
    count(msgs) == 1
}

# EC2 permits at most 255 characters.
test_rejects_description_over_255_characters if {
    description := sprintf("%256s", [""])
    count(description) == 256
    msgs := main.deny with input as security_group_input(description)
    count(msgs) == 1
}

# Omitting the optional description is valid because the provider supplies a default.
test_allows_missing_description if {
    msgs := main.deny with input as [{
        "contents": {
            "resource": {
                "aws_security_group": {
                    "example": [{}]
                }
            }
        }
    }]
    count(msgs) == 0
}

# Boundary: exactly 255 characters is valid.
test_accepts_255_characters if {
    msgs := main.deny with input as security_group_input(sprintf("%255s", [""]))
    count(msgs) == 0
}

# Non-ASCII is outside the EC2-permitted set.
test_rejects_non_ascii if {
    msgs := main.deny with input as security_group_input("Café ALB")
    count(msgs) == 1
}

# A newline is outside the EC2-permitted set.
test_rejects_newline if {
    msgs := main.deny with input as security_group_input("line1\nline2")
    count(msgs) == 1
}

