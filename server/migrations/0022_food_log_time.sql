CREATE TRIGGER daily_feedback_food_time_changed AFTER UPDATE OF logged_at ON food_logs
WHEN OLD.logged_at IS NOT NEW.logged_at BEGIN
  UPDATE daily_feedback_requests SET needs_refresh = 1
  WHERE tenant_id = NEW.tenant_id AND local_date = NEW.local_date
    AND review_kind = 'daily' AND needs_refresh = 0;
END;
