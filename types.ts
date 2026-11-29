export type Role = 'owner' | 'manager' | 'cashier' | 'staff' | 'rider' | 'investor';

export type Profile = { id: string; full_name: string; role: Role; active: boolean };
export type Branch = { id: string; code: string; name: string; address: string | null };

export type SalesSummary = {
  orders: number; gross_sales: number; discounts: number; voids: number; void_count: number;
  cancellations: number; cancel_count: number; adjustments: number; net_sales: number;
  credit_sales: number; paid_at_sale: number; collections: number; refunds: number;
  money_received: number; outstanding_now: number;
  paid_at_sale_by_method: Record<string, number>;
  collections_by_method: Record<string, number>;
  refunds_by_method: Record<string, number>;
};

export type TripRow = {
  trip_id: string; trip_no: string; type: 'pickup' | 'delivery';
  status: 'scheduled' | 'enroute' | 'done' | 'failed' | 'cancelled';
  status_reason: string | null; scheduled_date: string; time_window: string;
  rider_id: string | null; rider_name: string | null; customer_name: string; phone: string | null;
  address: string; landmark: string | null; notes: string | null;
  order_id: string | null; order_no: string | null; order_status: string | null;
  balance: number; allow_balance: boolean; details: Record<string, unknown>; late: boolean;
};

export type OrderRow = {
  id: string; order_no: string; order_date: string; branch_id: string; customer_id: string | null;
  net_total: number; paid: number; balance: number; status: string; due_date: string;
};

/** Role → which screens appear in the sidebar. Matches spec.md section 1. */
export const NAV: Record<Role, string[]> = {
  owner: ['dashboard', 'pos', 'orders', 'receivables', 'production', 'delivery', 'shift', 'customers', 'reports'],
  manager: ['dashboard', 'pos', 'orders', 'receivables', 'production', 'delivery', 'shift', 'customers', 'reports'],
  cashier: ['pos', 'orders', 'receivables', 'production', 'delivery', 'shift', 'customers'],
  staff: ['production', 'delivery', 'orders'],
  rider: ['delivery', 'shift'],
  investor: ['dashboard'],
};

export const ROLE_LABEL: Record<Role, string> = {
  owner: 'Owner', manager: 'Manager', cashier: 'Cashier',
  staff: 'Laundry staff', rider: 'Rider / delivery', investor: 'Investor',
};
