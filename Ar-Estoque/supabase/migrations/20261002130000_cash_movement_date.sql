BEGIN;

ALTER TABLE public.cash_movements ADD COLUMN IF NOT EXISTS movement_date date;

UPDATE public.cash_movements m SET movement_date = e.payment_date
FROM public.service_payment_events e WHERE m.payment_event_id = e.id AND m.movement_date IS NULL;

UPDATE public.cash_movements m SET movement_date = e.payment_date
FROM public.service_payment_events e WHERE m.reversed_payment_event_id = e.id AND m.movement_date IS NULL;

UPDATE public.cash_movements m SET movement_date = r.register_date
FROM public.cash_registers r WHERE r.id = m.cash_register_id AND m.movement_date IS NULL;

UPDATE public.cash_movements SET movement_date = (created_at AT TIME ZONE 'America/Sao_Paulo')::date
WHERE movement_date IS NULL;

ALTER TABLE public.cash_movements ALTER COLUMN movement_date SET NOT NULL;

DROP FUNCTION IF EXISTS public.record_cash_movement(uuid,text,text,numeric,text,text);
DROP FUNCTION IF EXISTS public.record_cash_movement(uuid,text,text,numeric,text,text,uuid);
DROP FUNCTION IF EXISTS public.record_cash_movement(uuid,text,text,numeric,text,text,date);
DROP FUNCTION IF EXISTS public.record_cash_movement(uuid,text,text,numeric,text,text,date,uuid);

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
  v_movement_date := coalesce(p_movement_date, v_register.register_date);
  IF v_movement_date > (clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::date THEN
    RAISE EXCEPTION 'Não é possível registrar uma movimentação em uma data futura.';
  END IF;
  IF v_movement_date <> v_register.register_date THEN
    RAISE EXCEPTION 'A data da movimentação deve ser igual à data operacional do caixa (%).', to_char(v_register.register_date,'DD/MM/YYYY');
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

CREATE OR REPLACE FUNCTION public.cash_register_snapshot(p_cash_register_id uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER STABLE SET search_path=public,pg_temp AS $$
DECLARE v_register public.cash_registers; v_result jsonb;
BEGIN
  PERFORM public.require_member();
  IF p_cash_register_id IS NULL THEN
    SELECT * INTO v_register FROM public.cash_registers WHERE status='aberto' ORDER BY opened_at DESC LIMIT 1;
  ELSE
    SELECT * INTO v_register FROM public.cash_registers WHERE id=p_cash_register_id;
  END IF;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT jsonb_build_object(
    'id',v_register.id,'register_date',v_register.register_date,'status',v_register.status,
    'opening_balance',v_register.opening_balance,'opening_user',v_register.opening_user,
    'opening_user_name',v_register.opening_user_name,'opened_at',v_register.opened_at,
    'closing_balance',v_register.closing_balance,'expected_cash',v_register.expected_cash,
    'counted_cash',v_register.counted_cash,'difference',v_register.difference,
    'closing_reason',v_register.closing_reason,'closed_by',v_register.closed_by,
    'closed_by_name',v_register.closed_by_name,'closed_at',v_register.closed_at,
    'income',coalesce(t.income,0),'outgoing',coalesce(t.outgoing,0),'adjustment',coalesce(t.adjustment,0),
    'expected_balance',round(v_register.opening_balance+coalesce(t.net,0),2),
    'expected_cash_live',round(v_register.opening_balance+coalesce(t.cash_net,0),2),
    'method_totals',jsonb_build_object(
      'dinheiro',round(v_register.opening_balance+coalesce(t.cash_net,0),2),
      'pix',coalesce(t.pix,0),'cartao',coalesce(t.cartao,0),'transferencia',coalesce(t.transferencia,0),'outro',coalesce(t.outro,0)
    ),
    'movements',coalesce((SELECT jsonb_agg(jsonb_build_object(
      'id',m.id,'type',m.type,'description',m.description,'amount',m.amount,'payment_method',m.payment_method,
      'source',m.source,'service_id',m.service_id,'service_number',s.number,'reason',m.reason,
      'movement_date',m.movement_date,'created_by',m.created_by,'created_by_name',m.created_by_name,'created_at',m.created_at
    ) ORDER BY m.created_at DESC,m.id DESC) FROM public.cash_movements m
      LEFT JOIN public.services s ON s.id=m.service_id
      WHERE m.cash_register_id=v_register.id),'[]'::jsonb)
  ) INTO v_result
  FROM (SELECT 1) seed
  LEFT JOIN LATERAL (
    SELECT coalesce(sum(amount) FILTER (WHERE type='entrada'),0) AS income,
      coalesce(abs(sum(amount) FILTER (WHERE type='saida')),0) AS outgoing,
      coalesce(sum(amount) FILTER (WHERE type='ajuste'),0) AS adjustment,
      coalesce(sum(amount),0) AS net,
      coalesce(sum(amount) FILTER (WHERE payment_method='dinheiro'),0) AS cash_net,
      coalesce(sum(amount) FILTER (WHERE payment_method='pix'),0) AS pix,
      coalesce(sum(amount) FILTER (WHERE payment_method='cartao'),0) AS cartao,
      coalesce(sum(amount) FILTER (WHERE payment_method='transferencia'),0) AS transferencia,
      coalesce(sum(amount) FILTER (WHERE payment_method='outro'),0) AS outro
    FROM public.cash_movements WHERE cash_register_id=v_register.id
  ) t ON true;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.register_payment(
  p_service_id uuid,p_payment_date date,p_payment_method text,p_expected_version integer DEFAULT NULL
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE s public.services; v_event_id uuid; v_register_id uuid;
BEGIN
  PERFORM public.require_member();
  PERFORM pg_advisory_xact_lock(82022026);
  SELECT * INTO s FROM public.services WHERE id=p_service_id FOR UPDATE;
  IF NOT FOUND OR s.status<>'confirmado' THEN RAISE EXCEPTION 'Apenas serviços confirmados podem receber pagamento'; END IF;
  IF p_payment_date IS NULL OR p_payment_date>(now() AT TIME ZONE 'America/Sao_Paulo')::date OR p_payment_method IS NULL OR p_payment_method NOT IN ('pix','dinheiro','cartao','transferencia','outro') THEN RAISE EXCEPTION 'Confira data e forma de pagamento'; END IF;
  IF s.payment_status='pago' THEN
    IF s.payment_date=p_payment_date AND s.payment_method=p_payment_method THEN RETURN; END IF;
    RAISE EXCEPTION 'Pagamento já registrado. Use a correção de pagamento.';
  END IF;
  IF p_expected_version IS NULL OR s.version<>p_expected_version THEN RAISE EXCEPTION 'O serviço mudou. Atualize a lista e confira o valor antes de receber.'; END IF;
  SELECT id INTO v_register_id FROM public.cash_registers WHERE status='aberto' FOR UPDATE;
  IF v_register_id IS NULL THEN RAISE EXCEPTION 'Abra o caixa antes de registrar o pagamento'; END IF;
  UPDATE public.services SET payment_status='pago',payment_date=p_payment_date,payment_method=p_payment_method,version=version+1,updated_at=clock_timestamp() WHERE id=s.id;
  INSERT INTO public.service_payment_events(service_id,amount,payment_date,payment_method,paid_by,posted_to_cash)
  VALUES(s.id,round(s.total_value,2),p_payment_date,p_payment_method,auth.uid(),s.total_value>0) RETURNING id INTO v_event_id;
  IF s.total_value>0 THEN
    INSERT INTO public.cash_movements(cash_register_id,type,description,amount,payment_method,source,service_id,payment_event_id,movement_date,created_by,created_by_name)
    SELECT v_register_id,'entrada','Pagamento do Serviço #'||s.number,round(s.total_value,2),p_payment_method,'service_payment',s.id,v_event_id,p_payment_date,auth.uid(),coalesce(nullif(btrim(name),''),'Usuário')
    FROM public.profiles WHERE id=auth.uid();
  END IF;
  PERFORM public.service_audit(s.id,'pagamento',jsonb_build_object('valor',s.total_value,'data',p_payment_date,'forma',p_payment_method,'caixa',v_register_id)::text);
END;
$$;

CREATE OR REPLACE FUNCTION public.reverse_payment(p_service_id uuid,p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE s public.services; e public.service_payment_events; v_register_id uuid;
BEGIN
  PERFORM public.require_member(true);
  PERFORM pg_advisory_xact_lock(82022026);
  IF coalesce(length(trim(p_reason)),0)=0 THEN RAISE EXCEPTION 'Informe a justificativa'; END IF;
  SELECT * INTO s FROM public.services WHERE id=p_service_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Serviço não encontrado'; END IF;
  IF s.payment_status<>'pago' THEN RETURN; END IF;
  SELECT * INTO e FROM public.service_payment_events WHERE service_id=s.id AND reversed_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Histórico do pagamento não encontrado; a correção foi cancelada'; END IF;
  IF e.posted_to_cash AND e.amount>0 THEN
    SELECT id INTO v_register_id FROM public.cash_registers WHERE status='aberto' FOR UPDATE;
    IF v_register_id IS NULL THEN RAISE EXCEPTION 'Abra o caixa para registrar o estorno deste pagamento'; END IF;
    INSERT INTO public.cash_movements(cash_register_id,type,description,amount,payment_method,source,service_id,reversed_payment_event_id,reversal_of,reason,movement_date,created_by,created_by_name)
    VALUES(v_register_id,'saida','Estorno do pagamento do Serviço #'||s.number,-e.amount,e.payment_method,'payment_reversal',s.id,
      e.id,(SELECT id FROM public.cash_movements WHERE payment_event_id=e.id),btrim(p_reason),e.payment_date,auth.uid(),
      coalesce((SELECT nullif(btrim(name),'') FROM public.profiles WHERE id=auth.uid()),'Usuário'));
  END IF;
  UPDATE public.service_payment_events SET reversed_at=clock_timestamp(),reversed_by=auth.uid(),reversal_reason=btrim(p_reason) WHERE id=e.id;
  PERFORM public.service_audit(s.id,'correcao_pagamento',jsonb_build_object('motivo',p_reason,'valor',s.total_value,'data_anterior',s.payment_date,'forma_anterior',s.payment_method,'estorno_no_caixa',e.posted_to_cash)::text);
  UPDATE public.services SET payment_status='pendente',payment_date=NULL,payment_method=NULL,version=version+1,updated_at=clock_timestamp() WHERE id=s.id;
END;
$$;

REVOKE ALL ON FUNCTION public.record_cash_movement(uuid,text,text,numeric,text,text,date) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.record_cash_movement(uuid,text,text,numeric,text,text,date,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.record_cash_movement(uuid,text,text,numeric,text,text,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.record_cash_movement(uuid,text,text,numeric,text,text,date,uuid) TO authenticated;

COMMIT;
