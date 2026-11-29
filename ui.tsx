/** Shared presentation pieces. Keep visuals here so screens stay about data. */

const STATUS_TONE: Record<string, string> = {
  New: 'bg-grey-soft text-ink2',
  Processing: 'bg-blue-soft text-blue', Washing: 'bg-blue-soft text-blue',
  Drying: 'bg-orange-soft text-orange', Folding: 'bg-violet-soft text-violet',
  Ready: 'bg-ok-soft text-ok', Released: 'bg-transparent text-ink3 ring-1 ring-line2',
  Cancelled: 'bg-bad-soft text-bad', 'On hold': 'bg-warn-soft text-warn',
  Scheduled: 'bg-grey-soft text-ink2', 'On the way': 'bg-blue-soft text-blue',
  'Picked up': 'bg-violet-soft text-violet', Delivered: 'bg-ok-soft text-ok',
  Failed: 'bg-bad-soft text-bad',
};

export function Tag({ children, status, brand }: { children?: React.ReactNode; status?: string; brand?: boolean }) {
  const tone = brand ? 'bg-brand-soft text-brand-deep' : STATUS_TONE[status ?? ''] ?? 'bg-grey-soft text-ink2';
  return <span className={`tag ${tone}`}>{status ? (status === 'Ready' ? 'Ready for release' : status) : children}</span>;
}

export function Card({ title, action, children, className = '' }: {
  title?: string; action?: React.ReactNode; children: React.ReactNode; className?: string;
}) {
  return (
    <section className={`card ${className}`}>
      {(title || action) && (
        <header className="mb-3.5 flex items-center gap-2.5">
          {title && <h2 className="mr-auto text-[1.02rem] font-semibold">{title}</h2>}
          {action}
        </header>
      )}
      {children}
    </section>
  );
}

export function Kpi({ label, value, sub }: { label: string; value: string; sub?: React.ReactNode }) {
  return (
    <div className="card flex flex-col gap-1.5 px-5 py-4">
      <span className="text-[0.84rem] font-medium text-ink2">{label}</span>
      <b className="text-[1.65rem] font-bold leading-tight tracking-tight">{value}</b>
      {sub && <div className="flex flex-wrap items-center gap-2 text-[0.8rem] text-ink3">{sub}</div>}
    </div>
  );
}

export function Empty({ children }: { children: React.ReactNode }) {
  return <p className="px-4 py-7 text-center text-[0.9rem] text-ink3">{children}</p>;
}

export function Notice({ tone = 'info', children }: { tone?: 'info' | 'warn' | 'bad'; children: React.ReactNode }) {
  const map = { info: 'bg-blue-soft', warn: 'bg-warn-soft', bad: 'bg-bad-soft' };
  return <div className={`flex flex-wrap items-center gap-2.5 rounded-[11px] px-3.5 py-2.5 text-[0.88rem] ${map[tone]}`}>{children}</div>;
}

export function Table({ head, children }: { head: React.ReactNode[]; children: React.ReactNode }) {
  return (
    <div className="overflow-x-auto rounded-card border border-line bg-surface shadow-sm2">
      <table className="w-full border-collapse">
        <thead>
          <tr>{head.map((h, i) => <th key={i} className={`th ${i ? 'text-right' : ''}`}>{h}</th>)}</tr>
        </thead>
        <tbody>{children}</tbody>
      </table>
    </div>
  );
}
