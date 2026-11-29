'use client';

import { useState } from 'react';
import { useRouter } from 'next/navigation';
import { browserClient } from '@/lib/supabase-browser';
import { friendlyError } from '@/lib/format';

/**
 * Two ways in, per spec.md section 5:
 *  - Owner, manager and investor: email + password.
 *  - Cashier, staff and rider: username + PIN, stored as a synthetic email.
 */
const STAFF_DOMAIN = '@staff.lavanderia.local';

export default function LoginForm({ next }: { next: string }) {
  const router = useRouter();
  const [mode, setMode] = useState<'staff' | 'email'>('staff');
  const [id, setId] = useState('');
  const [secret, setSecret] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');

  async function signIn(e: React.FormEvent) {
    e.preventDefault();
    setBusy(true);
    setError('');
    const email = mode === 'staff' ? `${id.trim().toLowerCase()}${STAFF_DOMAIN}` : id.trim();
    const { error } = await browserClient().auth.signInWithPassword({ email, password: secret });
    if (error) {
      setError(mode === 'staff' ? 'That username or PIN is wrong.' : friendlyError(error));
      setSecret('');
      setBusy(false);
      return;
    }
    router.replace(next);
    router.refresh();
  }

  return (
    <>
      <div className="mb-5 flex gap-1 rounded-ctl border border-line2 bg-surface p-1">
        {([['staff', 'Shop staff'], ['email', 'Owner / manager']] as const).map(([k, label]) => (
          <button
            key={k}
            type="button"
            onClick={() => { setMode(k); setId(''); setSecret(''); setError(''); }}
            aria-pressed={mode === k}
            className={`flex-1 rounded-[8px] px-3 py-1.5 text-sm font-semibold ${mode === k ? 'bg-brand-soft text-brand-deep' : 'text-ink2 hover:text-ink'}`}
          >
            {label}
          </button>
        ))}
      </div>

      <form onSubmit={signIn} className="grid gap-3">
        <div className="grid gap-1.5">
          <label className="field-label" htmlFor="id">{mode === 'staff' ? 'Username' : 'Email'}</label>
          <input id="id" className="input" value={id} onChange={(e) => setId(e.target.value)}
            autoComplete={mode === 'staff' ? 'username' : 'email'}
            inputMode={mode === 'staff' ? 'text' : 'email'} autoCapitalize="none" required />
        </div>
        <div className="grid gap-1.5">
          <label className="field-label" htmlFor="secret">{mode === 'staff' ? 'PIN' : 'Password'}</label>
          <input id="secret" className="input" type="password" value={secret} onChange={(e) => setSecret(e.target.value)}
            inputMode={mode === 'staff' ? 'numeric' : 'text'} autoComplete="current-password" required />
        </div>
        {error && <p role="alert" className="rounded-ctl border border-bad-soft bg-bad-soft px-3 py-2 text-sm">{error}</p>}
        <button className="btn btn-primary mt-1 min-h-[50px] text-base" disabled={busy}>
          {busy ? 'Signing in…' : 'Sign in'}
        </button>
      </form>
      <p className="mt-4 text-[0.84rem] text-ink3">
        Accounts are created by the owner in Settings. If you can&apos;t get in, ask them to reset your PIN.
      </p>
    </>
  );
}
