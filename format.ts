export const peso = (n: number | null | undefined) =>
  '₱' + (Math.round((Number(n) || 0) * 100) / 100).toLocaleString('en-PH', { minimumFractionDigits: 2, maximumFractionDigits: 2 });

export const fmtDate = (s: string | null | undefined) =>
  s ? new Date(s + 'T00:00:00').toLocaleDateString('en-PH', { month: 'short', day: 'numeric', year: 'numeric' }) : '';

/** Business date in the Philippines, matching biz_today() in the database. */
export const bizToday = () =>
  new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Manila', year: 'numeric', month: '2-digit', day: '2-digit' }).format(new Date());

export const addDays = (d: string, n: number) => {
  const x = new Date(d + 'T00:00:00');
  x.setDate(x.getDate() + n);
  return x.toISOString().slice(0, 10);
};

/** Database error codes → plain language, per spec.md section 4. */
const MESSAGES: Record<string, string> = {
  NOT_SIGNED_IN: 'Your session ended. Sign in again.',
  ROLE_NOT_ALLOWED: "Your role can't do this.",
  BRANCH_NOT_ALLOWED: "You're not assigned to that branch.",
  APPROVAL_REQUIRED: 'A manager has to approve this.',
  APPROVAL_INVALID: "That PIN doesn't match. Ask the manager to enter it again.",
  OPEN_SHIFT_REQUIRED: 'Open your shift before taking payment.',
  AMOUNT_EXCEEDS_BALANCE: 'That is more than the balance. Give change for the extra.',
  REFERENCE_REQUIRED: 'Enter the reference number for that payment method.',
  REFERENCE_ALREADY_USED: 'That reference number was already used for another payment. Check the transaction in the merchant app.',
  MACHINE_BUSY: 'That machine is already running. Finish its cycle first.',
  LAUNDRY_NOT_READY: "The laundry isn't ready for release yet.",
  FULL_PAYMENT_REQUIRED: "Collect the full balance, or mark the trip “Couldn't complete” and bring the laundry back.",
  RIDER_NOT_IN_BRANCH: "That rider isn't assigned to this branch. The owner can add it in Settings → Users & PINs.",
  DELIVERY_ALREADY_SCHEDULED: 'This order already has a delivery scheduled.',
  PICKUP_NOT_AVAILABLE: 'That pickup already has an order.',
  TRIP_NOT_STARTED: 'Start the trip first.',
  TRIP_NOT_FOUND: "That run isn't yours, or it no longer exists.",
  BAGS_REQUIRED: 'Enter how many bags you picked up.',
  REASON_REQUIRED: 'Enter a reason.',
  ADDRESS_REQUIRED: 'Enter the address.',
  CUSTOMER_REQUIRED: 'Choose a customer first.',
};

export function friendlyError(e: unknown): string {
  const raw = typeof e === 'string' ? e : (e as { message?: string })?.message ?? '';
  for (const code of Object.keys(MESSAGES)) if (raw.includes(code)) return MESSAGES[code];
  return raw || 'Something went wrong. Try again.';
}
