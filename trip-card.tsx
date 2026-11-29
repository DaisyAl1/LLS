'use client';

import { useState, useTransition } from 'react';
import { peso, fmtDate } from '@/lib/format';
import { Tag } from '@/components/ui';
import type { Role, TripRow } from '@/lib/types';
import { completeDelivery, completePickup, failTrip, startTrip, type Result } from './actions';

const STATUS_LABEL = (t: TripRow) => {
  if (t.status === 'done') return t.type === 'pickup' ? (t.order_id ? 'Received at shop' : 'Picked up') : 'Delivered';
  return { scheduled: 'Scheduled', enroute: 'On the way', failed: 'Failed', cancelled: 'Cancelled' }[t.status];
};

const FAIL_REASONS = ['Customer not home', 'Wrong or unclear address', 'Customer could not pay',
  'Customer refused / asked to reschedule', 'Vehicle or weather problem', 'Other'];

export default function TripCard({ trip, role }: { trip: TripRow; role: Role }) {
  const [pending, start] = useTransition();
  const [error, setError] = useState('');
  const [form, setForm] = useState<null | 'fail' | 'done'>(null);
  const [amount, setAmount] = useState(String(trip.balance ?? 0));
  const [reference, setReference] = useState('');
  const [receivedBy, setReceivedBy] = useState('');
  const [bags, setBags] = useState('1');
  const [estKg, setEstKg] = useState('');
  const [note, setNote] = useState('');
  const [reason, setReason] = useState(FAIL_REASONS[0]);

  const run = (fn: () => Promise<Result>) => start(async () => {
    setError('');
    const r = await fn();
    if (!r.ok) setError(r.error); else setForm(null);
  });

  const tel = trip.phone?.replace(/[^\d+]/g, '');
  const maps = `https://www.google.com/maps/search/?api=1&query=${encodeURIComponent(trip.address)}`;
  const canRun = role !== 'rider' || true; // trip_board already filtered a rider's own runs

  return (
    <article className={`flex flex-col gap-2 rounded-[6px_14px_14px_6px] border border-line bg-surface p-4 shadow-sm2 border-l-4 ${
      trip.type === 'pickup' ? 'border-l-accent' : 'border-l-brand'} ${trip.late ? 'ring-1 ring-bad-soft' : ''}`}>
      <div className="flex flex-wrap items-center gap-2">
        <span className={`rounded-[6px] px-2 py-0.5 text-[0.72rem] font-bold ${trip.type === 'pickup' ? 'bg-accent-soft text-ok' : 'bg-brand-soft text-brand-deep'}`}>
          {trip.type === 'pickup' ? 'Pickup' : 'Delivery'}
        </span>
        <Tag brand>{trip.trip_no}</Tag>
        <Tag status={STATUS_LABEL(trip)} />
        <b className={`ml-auto text-[0.84rem] ${trip.late ? 'font-bold text-bad' : ''}`}>
          {trip.scheduled_date !== fmtDate(trip.scheduled_date) && ''}{trip.time_window}{trip.late ? ' · late' : ''}
        </b>
      </div>

      <div>
        <b>{trip.customer_name}</b>
        {trip.order_no && <span className="text-[0.84rem] text-ink3"> · {trip.order_no} · {trip.order_status}</span>}
      </div>
      <p className="text-[0.84rem]">{trip.address}{trip.landmark && <><br /><span className="text-ink3">Landmark: {trip.landmark}</span></>}</p>
      {trip.notes && <p className="text-[0.84rem]">⚑ {trip.notes}</p>}

      <div className="flex flex-wrap gap-3.5 text-[0.84rem]">
        <span>Rider: <b>{trip.rider_name ?? 'Unassigned'}</b></span>
        {trip.type === 'delivery' && trip.status !== 'done' && (
          trip.balance > 0 ? <span>Collect <b className="text-bad">{peso(trip.balance)}</b>{trip.allow_balance && ' (balance OK’d)'}</span>
            : <span className="pill bg-ok-soft text-ok">Paid</span>
        )}
        {trip.status === 'failed' && <span className="font-semibold text-bad">{trip.status_reason}</span>}
      </div>

      {error && <p role="alert" className="rounded-ctl bg-bad-soft px-3 py-2 text-[0.84rem]">{error}</p>}

      {form === 'done' && trip.type === 'delivery' && (
        <div className="grid gap-2 rounded-ctl bg-surface2 p-3">
          {trip.balance > 0 && (
            <>
              <label className="field-label" htmlFor={`a${trip.trip_id}`}>Amount collected</label>
              <input id={`a${trip.trip_id}`} className="input" inputMode="decimal" value={amount} onChange={(e) => setAmount(e.target.value)} />
              <label className="field-label" htmlFor={`r${trip.trip_id}`}>Reference no. (QR / card only)</label>
              <input id={`r${trip.trip_id}`} className="input" value={reference} onChange={(e) => setReference(e.target.value)} />
            </>
          )}
          <label className="field-label" htmlFor={`n${trip.trip_id}`}>Received by (optional)</label>
          <input id={`n${trip.trip_id}`} className="input" value={receivedBy} onChange={(e) => setReceivedBy(e.target.value)} />
          <div className="flex gap-2">
            <button className="btn btn-sm" onClick={() => setForm(null)}>Cancel</button>
            <button className="btn btn-sm btn-primary" disabled={pending}
              onClick={() => run(() => completeDelivery({ tripId: trip.trip_id, amount: Number(amount) || 0, methodId: null, reference, receivedBy }))}>
              Confirm delivery
            </button>
          </div>
          {trip.balance > 0 && <p className="text-[0.8rem] text-ink3">Cash is assumed. Claude Code adds the method picker with the rest of the POS.</p>}
        </div>
      )}

      {form === 'done' && trip.type === 'pickup' && (
        <div className="grid gap-2 rounded-ctl bg-surface2 p-3">
          <label className="field-label" htmlFor={`b${trip.trip_id}`}>Number of bags</label>
          <input id={`b${trip.trip_id}`} className="input" inputMode="numeric" value={bags} onChange={(e) => setBags(e.target.value)} />
          <label className="field-label" htmlFor={`k${trip.trip_id}`}>Estimated kg (optional)</label>
          <input id={`k${trip.trip_id}`} className="input" inputMode="decimal" value={estKg} onChange={(e) => setEstKg(e.target.value)} />
          <label className="field-label" htmlFor={`no${trip.trip_id}`}>Notes</label>
          <input id={`no${trip.trip_id}`} className="input" value={note} onChange={(e) => setNote(e.target.value)} />
          <div className="flex gap-2">
            <button className="btn btn-sm" onClick={() => setForm(null)}>Cancel</button>
            <button className="btn btn-sm btn-primary" disabled={pending}
              onClick={() => run(() => completePickup(trip.trip_id, Number(bags) || 0, estKg ? Number(estKg) : null, note))}>
              Confirm pickup
            </button>
          </div>
        </div>
      )}

      {form === 'fail' && (
        <div className="grid gap-2 rounded-ctl bg-surface2 p-3">
          <label className="field-label" htmlFor={`f${trip.trip_id}`}>What happened?</label>
          <select id={`f${trip.trip_id}`} className="input" value={reason} onChange={(e) => setReason(e.target.value)}>
            {FAIL_REASONS.map((r) => <option key={r}>{r}</option>)}
          </select>
          <div className="flex gap-2">
            <button className="btn btn-sm" onClick={() => setForm(null)}>Go back</button>
            <button className="btn btn-sm btn-danger" disabled={pending} onClick={() => run(() => failTrip(trip.trip_id, reason))}>
              Mark as not completed
            </button>
          </div>
        </div>
      )}

      {!form && (
        <div className="flex flex-wrap gap-1.5">
          {tel && <a className="btn btn-sm" href={`tel:${tel}`}>Call</a>}
          <a className="btn btn-sm" href={maps} target="_blank" rel="noopener">Map</a>
          {canRun && trip.status === 'scheduled' && (
            <button className="btn btn-sm btn-primary" disabled={pending} onClick={() => run(() => startTrip(trip.trip_id))}>Start trip</button>
          )}
          {canRun && trip.status === 'enroute' && (
            <>
              <button className="btn btn-sm btn-primary" onClick={() => setForm('done')}>
                {trip.type === 'pickup' ? 'Picked up' : 'Delivered'}
              </button>
              <button className="btn btn-sm btn-danger" onClick={() => setForm('fail')}>Couldn&apos;t complete</button>
            </>
          )}
        </div>
      )}
    </article>
  );
}
