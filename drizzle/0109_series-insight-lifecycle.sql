-- Only the new tables carry triggers. The normal analysis writer and cleanup
-- remain independent, even before any consumer supports reservations.
CREATE FUNCTION public.insight_request_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.operation = 'ocr' AND NOT EXISTS (
      SELECT 1 FROM public.series_analysis_job_requests r
      WHERE r.id = NEW.analysis_request_id AND r.game_title_id = NEW.game_title_id
        AND r.input_revision = NEW.input_revision AND r.trigger = 'match_mutation'
        AND r.status IN ('pending','assigned') FOR SHARE
    ) THEN RAISE EXCEPTION 'invalid analysis reservation source' USING ERRCODE = '23514';
    END IF;
    IF NEW.status NOT IN ('waiting','ready') OR (NEW.operation = 'ocr' AND NEW.status <> 'waiting')
      OR NOT EXISTS (SELECT 1 FROM public.momo_login_accounts a
        WHERE a.id = NEW.requested_by AND a.login_enabled
          AND (NEW.operation = 'ocr' OR a.role IN ('admin','operator')) FOR SHARE)
    THEN RAISE EXCEPTION 'invalid insight request' USING ERRCODE = '23514';
    END IF;
  ELSIF (NEW.id,NEW.game_title_id,NEW.requested_by,NEW.operation,NEW.idempotency_key_hash,
      NEW.request_hash,NEW.analysis_request_id,NEW.input_revision,NEW.max_targets,NEW.max_micros,NEW.created_at)
    IS DISTINCT FROM
    (OLD.id,OLD.game_title_id,OLD.requested_by,OLD.operation,OLD.idempotency_key_hash,
      OLD.request_hash,OLD.analysis_request_id,OLD.input_revision,OLD.max_targets,OLD.max_micros,OLD.created_at)
    OR NOT ((OLD.status = 'waiting' AND NEW.status IN ('ready','failed','cancelled'))
      OR (OLD.status = 'ready' AND NEW.status IN ('attached','reconfirm','cancelled','failed')
        AND OLD.artifact_id = NEW.artifact_id))
  THEN RAISE EXCEPTION 'invalid insight request transition' USING ERRCODE = '23514';
  END IF;
  IF NEW.status = 'ready' AND NOT EXISTS (
    SELECT 1 FROM public.series_analysis_title_states t
    JOIN public.series_analysis_artifact_identities i
      ON (i.id,i.game_title_id) = (t.current_artifact_id,t.game_title_id)
    JOIN public.series_analysis_artifacts a ON a.id = i.legacy_id
    WHERE (t.game_title_id,t.current_artifact_id) = (NEW.game_title_id,NEW.artifact_id)
      AND a.status = 'published' AND a.input_revision >= NEW.input_revision FOR SHARE OF t
  ) THEN RAISE EXCEPTION 'reservation requires a matching publication' USING ERRCODE = '23514';
  END IF;
  IF NEW.status = 'attached' AND NOT EXISTS (
    SELECT 1 FROM public.series_insight_batches b WHERE b.id = NEW.batch_id
      AND b.mode = CASE WHEN NEW.operation = 'rebuild' THEN 'rebuild' ELSE 'fill' END
      AND (NEW.max_targets IS NULL OR (b.target_count <= NEW.max_targets AND b.required_micros <= NEW.max_micros))
  ) THEN RAISE EXCEPTION 'unconfirmed batch size or operation' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END $$;
--> statement-breakpoint
CREATE TRIGGER insight_request_guard BEFORE INSERT OR UPDATE ON public.series_insight_requests
FOR EACH ROW EXECUTE FUNCTION public.insight_request_guard();
--> statement-breakpoint
-- A batch can enter the dispatch queue only once, after every non-reused
-- target has a funded attempt in the same month.
CREATE FUNCTION public.insight_batch_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NOT (NEW.status IN ('preparing','insufficient','cancelled','failed')
      OR (NEW.status = 'succeeded' AND NEW.target_count = 0))
      OR NOT EXISTS (SELECT 1 FROM public.series_analysis_title_states t
        JOIN public.series_insight_controls c USING (game_title_id)
        WHERE t.game_title_id = NEW.game_title_id AND t.current_artifact_id = NEW.artifact_id
          AND c.enabled AND c.config_key = NEW.config_key FOR SHARE OF t,c)
    THEN RAISE EXCEPTION 'batch requires the current enabled publication' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  END IF;
  IF (NEW.id,NEW.artifact_id,NEW.game_title_id,NEW.config_key,NEW.mode,NEW.target_count,NEW.required_micros,NEW.created_at)
    IS DISTINCT FROM
    (OLD.id,OLD.artifact_id,OLD.game_title_id,OLD.config_key,OLD.mode,OLD.target_count,OLD.required_micros,OLD.created_at)
    OR NOT ((OLD.status = 'preparing' AND NEW.status = 'running')
      OR (OLD.status = 'running' AND NEW.status IN ('succeeded','failed','partial','cancelled','insufficient')))
  THEN RAISE EXCEPTION 'invalid insight batch transition' USING ERRCODE = '23514';
  END IF;
  IF NEW.status = 'running' THEN
    IF NOT (SELECT count(*) = NEW.target_count AND sum(max_micros) = NEW.required_micros
          AND count(DISTINCT month) = 1 AND bool_and(status = 'queued')
          FROM public.series_insight_attempts WHERE batch_id = NEW.id)
    THEN RAISE EXCEPTION 'incomplete batch reservation' USING ERRCODE = '23514';
    END IF;
  ELSIF EXISTS (SELECT 1 FROM public.series_insight_attempts WHERE batch_id = NEW.id
          AND (status IN ('queued','leased','sending') OR (NEW.status = 'succeeded' AND status <> 'succeeded')))
  THEN RAISE EXCEPTION 'unfinished insight batch' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END $$;
--> statement-breakpoint
CREATE TRIGGER insight_batch_guard BEFORE INSERT OR UPDATE ON public.series_insight_batches
FOR EACH ROW EXECUTE FUNCTION public.insight_batch_guard();
--> statement-breakpoint
CREATE FUNCTION public.insight_batch_complete() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.series_insight_batches WHERE id = NEW.id AND status = 'preparing')
  THEN RAISE EXCEPTION 'partial batch cannot commit' USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END $$;
--> statement-breakpoint
CREATE CONSTRAINT TRIGGER insight_batch_complete AFTER INSERT ON public.series_insight_batches
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.status = 'preparing')
EXECUTE FUNCTION public.insight_batch_complete();
--> statement-breakpoint
CREATE FUNCTION public.insight_attempt_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'queued' OR NOT EXISTS (
      SELECT 1 FROM public.series_insight_batches WHERE id = NEW.batch_id AND status = 'preparing' FOR UPDATE
    ) THEN RAISE EXCEPTION 'closed batch or invalid initial attempt' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  END IF;
  IF (NEW.id,NEW.batch_id,NEW.game_title_id,NEW.artifact_id,NEW.scope_key,NEW.member_id,
      NEW.binding,NEW.max_micros,NEW.created_at)
    IS DISTINCT FROM
    (OLD.id,OLD.batch_id,OLD.game_title_id,OLD.artifact_id,OLD.scope_key,OLD.member_id,
      OLD.binding,OLD.max_micros,OLD.created_at)
    OR (OLD.sent_at IS NOT NULL AND NEW.sent_at IS DISTINCT FROM OLD.sent_at)
    OR (OLD.month <> NEW.month AND NOT (OLD.status = 'queued' AND NEW.status = 'queued' AND OLD.month < NEW.month))
  THEN RAISE EXCEPTION 'immutable insight attempt' USING ERRCODE = '23514';
  END IF;
  IF NOT (
      (OLD.status = 'queued' AND NEW.status IN ('cancelled','leased'))
      OR (OLD.status = 'queued' AND NEW.status = 'queued' AND OLD.month < NEW.month)
      OR (OLD.status = 'leased' AND NEW.status = 'cancelled')
      OR (OLD.status = 'leased' AND NEW.status = 'queued' AND OLD.lease_until <= clock_timestamp())
      OR (OLD.status = 'leased' AND NEW.status = 'sending' AND OLD.lease_id = NEW.lease_id
          AND OLD.lease_until > clock_timestamp() AND NEW.lease_until > clock_timestamp())
      OR (OLD.status = 'sending' AND NEW.status IN ('unknown','succeeded','failed'))
      OR (NEW.status = 'settled' AND OLD.status IN ('unknown','settled') AND EXISTS (
          SELECT 1 FROM public.series_insight_settlements s WHERE s.attempt_id = NEW.id
            AND s.action = CASE WHEN OLD.status = 'unknown' THEN 'resolve' ELSE 'correct' END
            AND s.amount_micros = NEW.charged_micros)
          AND NEW.failure_code IS NOT DISTINCT FROM OLD.failure_code
          AND NEW.failure_field IS NOT DISTINCT FROM OLD.failure_field
          AND (OLD.finished_at IS NULL OR NEW.finished_at = OLD.finished_at))
  ) THEN RAISE EXCEPTION 'invalid insight attempt transition' USING ERRCODE = '23514';
  END IF;
  IF NEW.status IN ('leased','sending') AND NOT EXISTS (
    SELECT 1 FROM public.series_insight_batches b
    JOIN public.series_analysis_title_states t USING (game_title_id)
    JOIN public.series_insight_controls c USING (game_title_id)
    WHERE b.id = NEW.batch_id AND b.status = 'running' AND b.artifact_id = t.current_artifact_id
      AND c.enabled AND c.config_key = b.config_key FOR SHARE OF b,t,c
  ) THEN RAISE EXCEPTION 'inactive insight dispatch' USING ERRCODE = '23514';
  END IF;
  IF NEW.status = 'sending' THEN
    NEW.sent_at := clock_timestamp();
    IF NEW.month <> date_trunc('month',NEW.sent_at AT TIME ZONE 'Asia/Tokyo')::date
      OR EXISTS (SELECT 1 FROM public.series_insight_attempts a WHERE a.batch_id = NEW.batch_id
        AND a.status IN ('queued','leased') AND a.month <> NEW.month)
    THEN RAISE EXCEPTION 'reserve the remaining batch in the dispatch month' USING ERRCODE = '23514';
    END IF;
  END IF;
  RETURN NEW;
END $$;
--> statement-breakpoint
CREATE TRIGGER insight_attempt_guard BEFORE INSERT OR UPDATE ON public.series_insight_attempts
FOR EACH ROW EXECUTE FUNCTION public.insight_attempt_guard();
--> statement-breakpoint
-- Apply deltas only to rows actually written (including conflicts). The
-- monthly row serializes concurrent operations. Its CHECK cancels a whole
-- transaction if even the last member of a batch exceeds the available sum.
CREATE FUNCTION public.insight_post_cost() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  reserve_delta bigint := CASE WHEN NEW.charged_micros IS NULL THEN NEW.max_micros ELSE 0 END;
  spend_delta bigint := coalesce(NEW.charged_micros,0);
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF OLD.month <> NEW.month THEN
      UPDATE public.series_insight_budgets SET reserved_micros = reserved_micros - OLD.max_micros
        WHERE month = OLD.month;
    ELSE
      reserve_delta := reserve_delta - CASE WHEN OLD.charged_micros IS NULL THEN OLD.max_micros ELSE 0 END;
      spend_delta := spend_delta - coalesce(OLD.charged_micros,0);
    END IF;
  END IF;
  IF reserve_delta <> 0 OR spend_delta <> 0 THEN
    UPDATE public.series_insight_budgets
      SET reserved_micros = reserved_micros + reserve_delta, spent_micros = spent_micros + spend_delta
      WHERE month = NEW.month;
    IF NOT FOUND THEN RAISE EXCEPTION 'missing budget month' USING ERRCODE = '23503';
    END IF;
  END IF;
  RETURN NULL;
END $$;
--> statement-breakpoint
CREATE TRIGGER insight_post_cost AFTER INSERT OR UPDATE ON public.series_insight_attempts
FOR EACH ROW EXECUTE FUNCTION public.insight_post_cost();
--> statement-breakpoint
-- Direct edits cannot manufacture room in a month or erase charges.
CREATE FUNCTION public.insight_budget_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF (TG_OP = 'INSERT' AND (NEW.spent_micros <> 0 OR NEW.reserved_micros <> 0))
    OR (TG_OP = 'UPDATE' AND (NEW.month <> OLD.month OR (pg_trigger_depth() = 1 AND
      (OLD.spent_micros,OLD.reserved_micros) <> (NEW.spent_micros,NEW.reserved_micros))))
  THEN RAISE EXCEPTION 'budget totals follow attempts' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END $$;
--> statement-breakpoint
CREATE TRIGGER insight_budget_guard BEFORE INSERT OR UPDATE ON public.series_insight_budgets
FOR EACH ROW EXECUTE FUNCTION public.insight_budget_guard();
--> statement-breakpoint
-- Charge the original dispatch month. Only an estimate can be corrected.
CREATE FUNCTION public.insight_settle() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.momo_login_accounts WHERE id = NEW.decided_by
            AND login_enabled AND role = 'admin' FOR SHARE)
  THEN RAISE EXCEPTION 'settlement requires an administrator' USING ERRCODE = '23514';
  END IF;
  UPDATE public.series_insight_attempts a
     SET charged_micros = NEW.amount_micros, status = 'settled',
         finished_at = coalesce(a.finished_at, clock_timestamp())
   WHERE a.id = NEW.attempt_id AND (NEW.basis <> 'maximum' OR NEW.amount_micros = a.max_micros)
     AND ((NEW.action = 'resolve' AND a.status = 'unknown')
       OR (NEW.action = 'correct' AND a.status = 'settled' AND EXISTS (
         SELECT 1 FROM public.series_insight_settlements s WHERE s.attempt_id = a.id
           AND s.action = 'resolve' AND s.basis = 'maximum')));
  IF NOT FOUND THEN RAISE EXCEPTION 'invalid insight settlement' USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END $$;
--> statement-breakpoint
CREATE TRIGGER insight_settle AFTER INSERT ON public.series_insight_settlements
FOR EACH ROW EXECUTE FUNCTION public.insight_settle();
--> statement-breakpoint
CREATE FUNCTION public.insight_reading_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.series_insight_attempts a
    JOIN public.series_insight_batches b ON b.id = a.batch_id
    JOIN public.series_analysis_title_states t ON t.game_title_id = a.game_title_id
    JOIN public.series_insight_controls c ON c.game_title_id = a.game_title_id
    WHERE a.id = NEW.attempt_id AND a.status = 'succeeded' AND a.artifact_id = t.current_artifact_id
      AND b.status = 'running' AND c.enabled AND c.config_key = b.config_key FOR SHARE OF t,b,c
  ) OR (TG_OP = 'UPDATE' AND (OLD.attempt_id = NEW.attempt_id
      OR (OLD.artifact_id,OLD.scope_key,OLD.member_id) <> (NEW.artifact_id,NEW.scope_key,NEW.member_id)))
  THEN RAISE EXCEPTION 'reading requires a new success for the current publication' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END $$;
--> statement-breakpoint
CREATE TRIGGER insight_reading_guard BEFORE INSERT OR UPDATE ON public.series_insight_readings
FOR EACH ROW EXECUTE FUNCTION public.insight_reading_guard();
--> statement-breakpoint
CREATE FUNCTION public.insight_history_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  RAISE EXCEPTION 'immutable insight history' USING ERRCODE = '23514';
END $$;
--> statement-breakpoint
CREATE TRIGGER insight_settlement_history BEFORE UPDATE OR DELETE ON public.series_insight_settlements
FOR EACH ROW EXECUTE FUNCTION public.insight_history_guard();
--> statement-breakpoint
CREATE TRIGGER insight_event_history BEFORE UPDATE OR DELETE ON public.series_insight_events
FOR EACH ROW EXECUTE FUNCTION public.insight_history_guard();
--> statement-breakpoint
CREATE TRIGGER insight_attempt_history BEFORE DELETE ON public.series_insight_attempts
FOR EACH ROW EXECUTE FUNCTION public.insight_history_guard();
--> statement-breakpoint
-- Rolling over a set of unsent attempts is one decision. Previously sent
-- attempts (including unresolved charges) keep their dispatch month.
CREATE FUNCTION public.insight_month_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF (SELECT count(DISTINCT month) FROM public.series_insight_attempts
      WHERE batch_id = NEW.batch_id AND status IN ('queued','leased')) > 1
  THEN RAISE EXCEPTION 'split monthly reservation' USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END $$;
--> statement-breakpoint
CREATE CONSTRAINT TRIGGER insight_month_guard AFTER UPDATE ON public.series_insight_attempts
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.month <> OLD.month)
EXECUTE FUNCTION public.insight_month_guard();
