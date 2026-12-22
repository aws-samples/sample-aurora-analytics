# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0

import os
import psycopg
from strands import Agent, tool
from strands.models import BedrockModel

# Connects as review_agent, which can only execute the two functions
conn = psycopg.connect(os.environ["AURORA_DSN"], autocommit=True)

@tool
def get_payment_context(payment_id: int) -> str:
    """Get a payment from Aurora with its card, device, and merchant history from the data lake."""
    return conn.execute("SELECT risk.payment_context(%s)::text", (payment_id,)).fetchone()[0]

@tool
def record_decision(payment_id: int, decision: str, reason: str) -> str:
    """Record a decision for a payment: approve, hold, or escalate, with a one-sentence reason."""
    review_id = conn.execute("SELECT risk.record_decision(%s, %s, %s)",
                             (payment_id, decision, reason)).fetchone()[0]
    return f"recorded review {review_id}"

# The global profile works in every Region that offers the model. To keep inference in one
# geography, set BEDROCK_MODEL_ID to a geographic profile, for example us.anthropic.claude-sonnet-5-5
model_id = os.environ.get("BEDROCK_MODEL_ID", "global.anthropic.claude-sonnet-5-5")

agent = Agent(
    model=BedrockModel(model_id=model_id),
    tools=[get_payment_context, record_decision],
    system_prompt="You are a fraud analyst. Get the payment's context, decide approve, "
                  "hold, or escalate, and record the decision with a one-sentence reason.",
)
agent("Review payment 900000001.")
print()
