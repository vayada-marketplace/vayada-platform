import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';

// VAY-2695: Concierge's AI sorting reaches one model through the EU profile, only while listed.
const concierge = readFileSync(new URL('../infra/concierge.tf', import.meta.url), 'utf8');
const ecs = readFileSync(new URL('../infra/ecs.tf', import.meta.url), 'utf8');
const tfvars = JSON.parse(readFileSync(new URL('../infra/concierge.auto.tfvars.json', import.meta.url), 'utf8'));
const policy = concierge.match(/resource "aws_iam_role_policy" "next_api_concierge_bedrock" \{([\s\S]*?)\n\}/)?.[1];

test('the role may call only Claude Haiku 4.5 through the EU inference profile, while a hotel is listed', () => {
  assert.ok(policy, 'aws_iam_role_policy.next_api_concierge_bedrock missing');
  assert.match(policy, /count = local\.concierge_ai_sorting \? 1 : 0/);
  assert.match(policy, /role\s+= aws_iam_role\.next_api_media\.id/);
  assert.deepEqual([...policy.matchAll(/Action\s*=\s*"([^"]+)"/g)].map((m) => m[1]), ['bedrock:InvokeModel', 'bedrock:InvokeModel']);
  assert.doesNotMatch(policy, /bedrock:\*|InvokeModelWithResponseStream|Converse|"\*"/);
  assert.match(policy, /Resource\s+= local\.concierge_haiku_profile_arn/);
  assert.match(policy, /foundation-model\/anthropic\.claude-haiku-4-5-20251001-v1:0"\]/);
  assert.match(policy, /StringEquals = \{ "bedrock:InferenceProfileArn" = local\.concierge_haiku_profile_arn \}/);
  assert.match(concierge, /concierge_haiku_profile_arn = "arn:aws:bedrock:\$\{var\.aws_region\}:\$\{var\.aws_account_id\}:inference-profile\/eu\.anthropic\.claude-haiku-4-5-20251001-v1:0"/);
  const regions = JSON.parse(concierge.match(/concierge_haiku_regions\s+= (\[[^\]]*\])/)[1]);
  assert.ok(regions.length > 0 && regions.every((region) => region.startsWith('eu-')), 'EU regions only');
});

test('next-api gets the hotels and the Bedrock provider only while a hotel is listed', () => {
  assert.match(concierge, /concierge_ai_sorting = local\.concierge_enabled && length\(var\.concierge_ai_sorting_property_ids\) > 0/);
  assert.match(concierge, /\], local\.concierge_ai_sorting \? \[\s*\{ name = "CONCIERGE_AI_SORTING_PROPERTY_IDS", value = join\(",", var\.concierge_ai_sorting_property_ids\) \},\s*\{ name = "AI_PROVIDERS_ENABLED", value = "bedrock" \},\s*\] : \[\]\) : \[\]/);
  assert.match(ecs, /setsubtract\(toset\(var\.concierge_ai_sorting_property_ids\), toset\(var\.concierge_property_ids\)\)/);
  for (const id of tfvars.concierge_ai_sorting_property_ids ?? []) assert.ok(tfvars.concierge_property_ids.includes(id));
});
