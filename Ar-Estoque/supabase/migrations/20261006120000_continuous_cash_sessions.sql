BEGIN;
-- Session dates are not unique; retain the existing single-open-session index.
ALTER TABLE public.cash_registers DROP CONSTRAINT IF EXISTS cash_registers_register_date_key;
CREATE OR REPLACE FUNCTION public.open_cash_register(p_register_date date,p_opening_balance numeric) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_id uuid;
BEGIN
  PERFORM public.require_member();
  PERFORM pg_advisory_xact_lock(82022026);
  IF p_register_date IS NULL THEN RAISE EXCEPTION 'Informe a data de abertura.'; END IF;
  IF p_register_date > (clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::date THEN
    RAISE EXCEPTION 'Não é possível abrir um caixa para uma data futura.';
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

CREATE OR REPLACE FUNCTION public.record_cash_movement(
  p_cash_register_id uuid,p_type text,p_description text,p_amount numeric,p_payment_method text,p_reason text DEFAULT NULL,p_movement_date date DEFAULT NULL
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_register public.cash_registers; v_amount numeric; v_id uuid; v_movement_date date;
BEGIN
  PERFORM public.require_member(p_type='ajuste');
  PERFORM pg_advisory_xact_lock(82022026);
  IF p_type NOT IN ('entrada','saida','ajuste') OR p_type IS NULL THEN RAISE EXCEPTION 'Tipo de movimentação inválido'; END IF;
  IF coalesce(length(btrim(p_description)),0)=0 THEN RAISE EXCEPTION 'Informe a descrição'; END IF;
  IF p_payment_method NOT IN ('pix','dinheiro','cartao','transferencia','outro') OR p_payment_method IS NULL THEN RAISE EXCEPTION 'Forma de pagamento inválida'; END IF;
  IF p_amount IS NULL OR p_amount::text IN ('NaN','Infinity','-Infinity') THEN RAISE EXCEPTION 'Informe um valor válido'; END IF;
  IF p_type IN ('entrada','saida') AND p_amount<=0 THEN RAISE EXCEPTION 'O valor deve ser maior que zero'; END IF;
  IF p_type='ajuste' AND (p_amount=0 OR coalesce(length(btrim(p_reason)),0)=0) THEN RAISE EXCEPTION 'O ajuste precisa de valor diferente de zero e motivo'; END IF;
  SELECT * INTO v_register FROM public.cash_registers WHERE id=p_cash_register_id FOR UPDATE;
  IF NOT FOUND OR v_register.status<>'aberto' THEN RAISE EXCEPTION 'É necessário um caixa aberto para registrar movimentações'; END IF;
  v_movement_date := coalesce(p_movement_date, (clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::date);
  IF v_movement_date > (clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::date THEN
    RAISE EXCEPTION 'Não é possível registrar uma movimentação em uma data futura.';
  END IF;
  v_amount:=round(CASE WHEN p_type='saida' THEN -p_amount ELSE p_amount END,2);
  IF v_amount=0 THEN RAISE EXCEPTION 'O valor precisa ser de pelo menos R$ 0,01'; END IF;
  INSERT INTO public.cash_movements(cash_register_id,type,description,amount,payment_method,source,reason,movement_date,created_by,created_by_name)
  SELECT p_cash_register_id,p_type,btrim(p_description),v_amount,p_payment_method,'manual',nullif(btrim(p_reason),''),v_movement_date,auth.uid(),coalesce(nullif(btrim(name),''),'Usuário')
  FROM public.profiles WHERE id=auth.uid() RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.record_cash_movement(
  p_cash_register_id uuid,p_type text,p_description text,p_amount numeric,p_payment_method text,p_reason text,p_movement_date date,p_request_id uuid
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE req public.operation_requests;
  payload jsonb := jsonb_build_array(p_cash_register_id,p_type,p_description,p_amount,p_payment_method,p_reason,p_movement_date);
  result uuid;
BEGIN
 PERFORM public.require_member(p_type='ajuste'); PERFORM pg_advisory_xact_lock(82022026);
 IF p_request_id IS NULL THEN RAISE EXCEPTION 'Identificador obrigatório'; END IF;
 SELECT * INTO req FROM public.operation_requests WHERE actor=auth.uid() AND request_id=p_request_id;
 IF FOUND THEN
  IF req.operation<>'cash_movement' OR req.payload IS DISTINCT FROM payload THEN RAISE EXCEPTION 'Identificador reutilizado com dados diferentes'; END IF;
  RETURN (req.result->>0)::uuid;
 END IF;
 result := public.record_cash_movement(p_cash_register_id,p_type,p_description,p_amount,p_payment_method,p_reason,p_movement_date);
 INSERT INTO public.operation_requests VALUES(auth.uid(),p_request_id,'cash_movement',payload,jsonb_build_array(result));
 RETURN result;
END; $$;

CREATE OR REPLACE FUNCTION public.cash_session_history(p_limit integer DEFAULT 90,p_before uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER STABLE SET search_path=public,pg_temp AS $$
DECLARE v_history jsonb;
BEGIN
  PERFORM public.require_member();
  SELECT coalesce(jsonb_agg(h.entry ORDER BY h.opened_at DESC,h.id DESC),'[]'::jsonb) INTO v_history
  FROM (
    SELECT r.opened_at,r.id,jsonb_build_object(
      'id',r.id,'register_date',r.register_date,'status',r.status,'opening_balance',r.opening_balance,
      'closing_balance',r.closing_balance,'expected_cash',r.expected_cash,'counted_cash',r.counted_cash,
      'difference',r.difference,'closing_reason',r.closing_reason,'opened_at',r.opened_at,
      'opening_user_name',r.opening_user_name,'closed_by_name',r.closed_by_name,'closed_at',r.closed_at,
      'income',coalesce(m.income,0),'outgoing',coalesce(m.outgoing,0),'adjustment',coalesce(m.adjustment,0)
    ) entry
    FROM public.cash_registers r
    LEFT JOIN LATERAL (
      SELECT coalesce(sum(amount) FILTER (WHERE type='entrada'),0) income,
        coalesce(abs(sum(amount) FILTER (WHERE type='saida')),0) outgoing,
        coalesce(sum(amount) FILTER (WHERE type='ajuste'),0) adjustment
      FROM public.cash_movements WHERE cash_register_id=r.id
    ) m ON true
    WHERE r.status='fechado' AND (p_before IS NULL OR (r.opened_at,r.id)<(SELECT opened_at,id FROM public.cash_registers WHERE id=p_before))
    ORDER BY r.opened_at DESC,r.id DESC LIMIT greatest(1,least(coalesce(p_limit,90),200))
  ) h;
  RETURN v_history;
END;
$$;
CREATE OR REPLACE FUNCTION public.open_cash_session(p_opened_at timestamptz,p_opening_balance numeric) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_id uuid;
BEGIN
  PERFORM public.require_member();
  IF p_opened_at IS NULL THEN RAISE EXCEPTION 'Informe a data/hora de abertura'; END IF;
  IF p_opened_at>clock_timestamp() THEN RAISE EXCEPTION 'Não é possível abrir um caixa para uma data futura.'; END IF;
  v_id:=public.open_cash_register((p_opened_at AT TIME ZONE 'America/Sao_Paulo')::date,p_opening_balance);
  UPDATE public.cash_registers SET opened_at=p_opened_at WHERE id=v_id;
  RETURN v_id;
END; $$;
REVOKE ALL ON FUNCTION public.open_cash_session(timestamptz,numeric),public.cash_session_history(integer,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.open_cash_session(timestamptz,numeric),public.cash_session_history(integer,uuid) TO authenticated;
COMMIT;
