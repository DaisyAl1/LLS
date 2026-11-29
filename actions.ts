'use server';

import { revalidatePath } from 'next/cache';
import { serverClient } from '@/lib/supabase-server';
import { friendlyError } from '@/lib/format';

export type Result = { ok: true } | { ok: false; error: string };

/**
 * Every write goes through an RPC: the database enforces the rules
 * (laundry must be Ready, full payment unless a manager allowed a balance,
 * the collection lands in the rider's own open shift).
 */
async function call(fn: string, payload: Record<string, unknown>): Promise<Result> {
  const supabase = await serverClient();
  const { error } = await supabase.rpc(fn, { p: payload });
  if (error) return { ok: false, error: friendlyError(error) };
  revalidatePath('/delivery');
  revalidatePath('/orders');
  return { ok: true };
}

export async function startTrip(tripId: string): Promise<Result> {
  return call('start_trip', { trip_id: tripId });
}

export async function failTrip(tripId: string, reason: string): Promise<Result> {
  return call('fail_trip', { trip_id: tripId, reason });
}

export async function completePickup(tripId: string, bags: number, estKg: number | null, note: string): Promise<Result> {
  return call('complete_pickup', { trip_id: tripId, bags, est_kg: estKg, note });
}

export async function completeDelivery(input: {
  tripId: string; amount: number; methodId: string | null; reference: string; receivedBy: string;
}): Promise<Result> {
  const supabase = await serverClient();
  const { data: { user } } = await supabase.auth.getUser();

  // The rider's own open shift receives the money.
  let shiftId: string | null = null;
  if (input.amount > 0) {
    const { data: shift } = await supabase
      .from('shifts').select('id').is('closed_at', null).eq('staff_id', user!.id).maybeSingle<{ id: string }>();
    if (!shift) return { ok: false, error: 'Open your shift first so the money you collect is counted when you remit.' };
    shiftId = shift.id;
  }

  return call('complete_delivery', {
    trip_id: input.tripId,
    amount: input.amount,
    method_id: input.methodId,
    reference: input.reference,
    shift_id: shiftId,
    received_by: input.receivedBy,
    payment_client_id: crypto.randomUUID(),
  });
}
