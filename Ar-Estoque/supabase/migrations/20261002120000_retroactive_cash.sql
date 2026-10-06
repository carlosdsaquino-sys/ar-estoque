BEGIN;

-- register_date is the operational date; timestamps retain their real defaults.
CREATE OR REPLACE FUNCTION public.open_cash_register(p_register_date date,p_opening_balance numeric) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_id uuid;
BEGIN
  PERFORM public.require_member();
  PERFORM pg_advisory_xact_lock(82022026);
  IF p_register_date IS NULL THEN RAISE EXCEPTION 'Informe a data do caixa.'; END IF;
  IF p_register_date > (clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::date THEN
    RAISE EXCEPTION 'Não é possível abrir um caixa para uma data futura.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cash_registers WHERE register_date=p_register_date) THEN
    RAISE EXCEPTION 'Já existe um caixa registrado para esta data.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cash_registers WHERE status='aberto') THEN
    RAISE EXCEPTION 'Outro caixa está aberto. Feche-o antes de abrir um novo caixa.';
  END IF;
  IF p_opening_balance IS NULL OR p_opening_balance < 0 OR p_opening_balance::text IN ('NaN','Infinity','-Infinity') THEN
    RAISE EXCEPTION 'Informe um saldo inicial válido, igual ou maior que zero';
  END IF;
  INSERT INTO public.cash_registers(register_date,opening_balance,opening_user,opening_user_name)
  SELECT p_register_date,round(p_opening_balance,2),auth.uid(),coalesce(nullif(btrim(name),''),'Usuário')
  FROM public.profiles WHERE id=auth.uid() RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- Enforce future-date protection at table level without validating/changing legacy rows.
CREATE OR REPLACE FUNCTION public.guard_cash_register_date() RETURNS trigger
LANGUAGE plpgsql SET search_path=public,pg_temp AS $$
BEGIN
  IF TG_OP='UPDATE' THEN
    IF NEW.register_date IS DISTINCT FROM OLD.register_date THEN
      RAISE EXCEPTION 'A data operacional de um caixa registrado não pode ser alterada.';
    END IF;
  ELSIF NEW.register_date > (clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::date THEN
    RAISE EXCEPTION 'Não é possível abrir um caixa para uma data futura.';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS guard_cash_register_date ON public.cash_registers;
CREATE TRIGGER guard_cash_register_date BEFORE INSERT OR UPDATE OF register_date ON public.cash_registers
FOR EACH ROW EXECUTE FUNCTION public.guard_cash_register_date();
REVOKE ALL ON FUNCTION public.guard_cash_register_date() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.open_cash_register(date,numeric) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.open_cash_register(date,numeric) TO authenticated;

-- Existing unique date / single open register indexes and NOT NULL movement FK remain.
-- register_payment and reverse_payment already post once to the open operational register.
COMMIT;
