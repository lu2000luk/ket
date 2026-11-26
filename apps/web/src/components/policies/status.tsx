// A behavior policy's status as a badge (05 §8.6.5: draft, learning, active, paused, halted).
import { StatusBadge } from "@/components/status-badge";
import { type MessageKey, t } from "@/lib/i18n";
import { POLICY_TONE, type PolicyStatus } from "@/lib/policies";

export function PolicyStatusBadge({ status }: { status: PolicyStatus }) {
  return <StatusBadge tone={POLICY_TONE[status]} label={t(`pol.status_${status}` as MessageKey)} />;
}
