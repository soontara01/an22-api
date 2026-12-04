-- V14 (E60): ขายราคาเต็ม — ไม่ใช้โปรทั้งบิล (แคชเชียร์ทุก role, ต้องมีเหตุผล)
--   บิลเก่า = ใช้โปรตามปกติ (false / '' / '')
ALTER TABLE dt_sales
  ADD COLUMN no_promotions boolean NOT NULL DEFAULT false,
  ADD COLUMN no_promotion_reason text NOT NULL DEFAULT '',
  ADD COLUMN no_promotion_by text NOT NULL DEFAULT '';

--   audit ใหม่: sale_no_promotion (POST /sales ที่ noPromotions, detail = เหตุผล)
ALTER TABLE dt_audit_log DROP CONSTRAINT dt_audit_log_action_check;
ALTER TABLE dt_audit_log ADD CONSTRAINT dt_audit_log_action_check CHECK (action IN (
  'login', 'login_failed', 'sale_void', 'manual_discount', 'sale_no_promotion', 'credit_note', 'tax_invoice_reissue',
  'stock_out', 'serial_remove', 'transfer_cancel', 'price_change', 'promotion_change',
  'user_change', 'user_password', 'owner_transfer', 'plan_change', 'signup', 'company_suspend',
  'company_reactivate', 'invoice_paid', 'company_export', 'deletion_request', 'deletion_cancel',
  'password_reset', 'menu_access', 'company_settings', 'branch_settings', 'branch_change',
  'terminal_change', 'shift_close_other', 'shift_approve', 'shift_adjust',
  'mfa_enable', 'mfa_disable', 'mfa_reset',
  'company_create', 'owner_setup_link', 'password_set'));
