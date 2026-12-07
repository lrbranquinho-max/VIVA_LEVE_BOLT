--
-- PostgreSQL database dump
--


-- Dumped from database version 17.6
-- Dumped by pg_dump version 18.6

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: private; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA private;


ALTER SCHEMA private OWNER TO postgres;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: pg_database_owner
--

CREATE SCHEMA public;


ALTER SCHEMA public OWNER TO pg_database_owner;

--
-- Name: departamento_produto; Type: TYPE; Schema: public; Owner: postgres
--

CREATE TYPE public.departamento_produto AS ENUM (
    'Marmitas',
    'Lanches Rápidos',
    'Proteínas',
    'Suplementos',
    'Caldos',
    'Naturais',
    'Moda Fitness',
    'Sua Dieta'
);


ALTER TYPE public.departamento_produto OWNER TO postgres;

--
-- Name: marketing_content_format; Type: TYPE; Schema: public; Owner: postgres
--

CREATE TYPE public.marketing_content_format AS ENUM (
    'FEED',
    'CAROUSEL',
    'REEL',
    'STORY',
    'POLL'
);


ALTER TYPE public.marketing_content_format OWNER TO postgres;

--
-- Name: marketing_content_status; Type: TYPE; Schema: public; Owner: postgres
--

CREATE TYPE public.marketing_content_status AS ENUM (
    'DRAFT',
    'PENDING_APPROVAL',
    'APPROVED',
    'SCHEDULED',
    'PUBLISHING',
    'PUBLISHED',
    'REJECTED',
    'ERROR'
);


ALTER TYPE public.marketing_content_status OWNER TO postgres;

--
-- Name: status_pedido; Type: TYPE; Schema: public; Owner: postgres
--

CREATE TYPE public.status_pedido AS ENUM (
    'Pendente',
    'Pago',
    'Em Preparo',
    'Saiu para Entrega',
    'Entregue',
    'Cancelado'
);


ALTER TYPE public.status_pedido OWNER TO postgres;

--
-- Name: codigo_entrega(bigint, uuid); Type: FUNCTION; Schema: private; Owner: postgres
--

CREATE FUNCTION private.codigo_entrega(p_pedido_id bigint, p_salt uuid) RETURNS text
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'private', 'extensions', 'pg_temp'
    AS $$
declare
  v_segredo bytea;
  v_numero bigint;
begin
  select segredo into v_segredo from private.entrega_segredo where id = true;
  v_numero := (('x' || substr(encode(extensions.hmac(
    convert_to(p_pedido_id::text || ':' || p_salt::text, 'utf8'),
    v_segredo,
    'sha256'
  ), 'hex'), 1, 8))::bit(32)::bigint % 1000000);
  return lpad(v_numero::text, 6, '0');
end;
$$;


ALTER FUNCTION private.codigo_entrega(p_pedido_id bigint, p_salt uuid) OWNER TO postgres;

--
-- Name: despachar_purchase_meta(); Type: FUNCTION; Schema: private; Owner: postgres
--

CREATE FUNCTION private.despachar_purchase_meta() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'vault', 'net', 'pg_temp'
    AS $$
declare v_secret text;
begin
  if new.event_name not in ('store_visit','product_view','add_to_cart','checkout_started','purchase')
     or coalesce(new.propriedades->'meta_consent','false'::jsonb) <> 'true'::jsonb then
    return new;
  end if;
  insert into public.meta_capi_entregas(event_id,status) values(new.event_id,'pending') on conflict(event_id) do nothing;
  -- Eventos do navegador são enviados imediatamente pela API, com user-agent/IP
  -- somente em trânsito. A fila acima garante retry. Purchase nasce no banco.
  if new.event_name <> 'purchase' then return new; end if;
  begin
    select decrypted_secret into v_secret from vault.decrypted_secrets where name='viva_leve_push_cron';
    if nullif(v_secret,'') is not null then
      perform net.http_post(
        url := 'https://kdhdtdwayqdbkxbbpawm.supabase.co/functions/v1/meta-conversions',
        headers := jsonb_build_object('Content-Type','application/json','x-cron-secret',v_secret),
        body := jsonb_build_object('event_id',new.event_id), timeout_milliseconds := 8000
      );
    end if;
  exception when others then
    raise warning 'Falha ao despachar CAPI para evento %: %',new.event_id,sqlerrm;
  end;
  return new;
end;
$$;


ALTER FUNCTION private.despachar_purchase_meta() OWNER TO postgres;

--
-- Name: enfileirar_documento_fiscal_automatico(); Type: FUNCTION; Schema: private; Owner: postgres
--

CREATE FUNCTION private.enfileirar_documento_fiscal_automatico() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'private', 'pg_temp'
    AS $$
declare v_cfg public.fiscal_configuracoes%rowtype;
begin
  if new.pedido_origem_id is not null
     or coalesce(new.pagamento_status,'') <> 'approved'
     or (tg_op='UPDATE' and coalesce(old.pagamento_status,'')='approved')
     or coalesce(new.status,'')='Cancelado'
     or round(coalesce(new.credito_valor_original,new.valor_total,new.total,0),2) <= 0 then
    return new;
  end if;
  select fc.* into v_cfg from public.fiscal_configuracoes fc
  join public.empresas e on e.id=fc.empresa_id
  where e.principal and e.ativo and fc.ativo and fc.modo='automatic' limit 1;
  if not found then return new; end if;
  insert into public.documentos_fiscais(
    empresa_id,configuracao_id,pedido_id,provedor,tipo_documento,ambiente,valor_total,payload_snapshot
  ) values (
    v_cfg.empresa_id,v_cfg.id,new.id,v_cfg.provedor,v_cfg.tipo_documento_padrao,v_cfg.ambiente,
    round(coalesce(new.credito_valor_original,new.valor_total,new.total,0),2),
    private.montar_snapshot_documento_fiscal(new.id)
  ) on conflict (pedido_id,tipo_documento) do nothing;
  return new;
end;
$$;


ALTER FUNCTION private.enfileirar_documento_fiscal_automatico() OWNER TO postgres;

--
-- Name: hash_codigo_entrega(text, uuid); Type: FUNCTION; Schema: private; Owner: postgres
--

CREATE FUNCTION private.hash_codigo_entrega(p_codigo text, p_salt uuid) RETURNS bytea
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'private', 'extensions', 'pg_temp'
    AS $$
declare
  v_segredo bytea;
begin
  select segredo into v_segredo from private.entrega_segredo where id = true;
  return extensions.hmac(
    convert_to(trim(p_codigo) || ':' || p_salt::text, 'utf8'),
    v_segredo,
    'sha256'
  );
end;
$$;


ALTER FUNCTION private.hash_codigo_entrega(p_codigo text, p_salt uuid) OWNER TO postgres;

--
-- Name: marketing_has_any_role(text[]); Type: FUNCTION; Schema: private; Owner: postgres
--

CREATE FUNCTION private.marketing_has_any_role(required_roles text[] DEFAULT NULL::text[]) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select (select auth.uid()) is not null
    and exists (
      select 1
      from public.marketing_user_roles r
      where lower(r.email) = lower((select auth.jwt())->>'email')
        and r.active
        and (required_roles is null or r.role = any(required_roles))
    );
$$;


ALTER FUNCTION private.marketing_has_any_role(required_roles text[]) OWNER TO postgres;

--
-- Name: marketing_seed_daily_engagement_suggestions(date); Type: FUNCTION; Schema: private; Owner: postgres
--

CREATE FUNCTION private.marketing_seed_daily_engagement_suggestions(p_date date DEFAULT ((now() AT TIME ZONE 'America/Sao_Paulo'::text))::date) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
declare
  inserted_count integer;
begin
  insert into public.marketing_engagement_suggestions (suggestion_date, slot, category)
  values
    (p_date, 1, 'MEDICAMENTOS_EMAGRECIMENTO'),
    (p_date, 2, 'INFLUENCIADORES_ALIMENTACAO'),
    (p_date, 3, 'ALIMENTACAO_E_SAUDE'),
    (p_date, 4, 'FITNESS_BRASILIA_REGIAO'),
    (p_date, 5, 'EMAGRECIMENTO_E_MUSCULACAO')
  on conflict do nothing;
  get diagnostics inserted_count = row_count;
  return inserted_count;
end;
$$;


ALTER FUNCTION private.marketing_seed_daily_engagement_suggestions(p_date date) OWNER TO postgres;

--
-- Name: montar_snapshot_documento_fiscal(bigint); Type: FUNCTION; Schema: private; Owner: postgres
--

CREATE FUNCTION private.montar_snapshot_documento_fiscal(p_pedido_id bigint) RETURNS jsonb
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public', 'auth', 'pg_temp'
    AS $$
  select jsonb_build_object(
    'pedido', jsonb_build_object(
      'id', p.id, 'valor_total', round(coalesce(p.credito_valor_original,p.valor_total,p.total,0),2),
      'subtotal', coalesce(p.subtotal_produtos,0), 'frete', coalesce(p.valor_frete,0),
      'desconto', coalesce(p.desconto_valor,0), 'meio_pagamento', p.meio_pagamento,
      'pago_em', p.pago_em, 'itens', p.itens
    ),
    'emitente', jsonb_build_object(
      'empresa_id', e.id, 'cnpj', e.cnpj, 'nome_fantasia', e.nome_fantasia,
      'razao_social', e.razao_social, 'inscricao_estadual', e.inscricao_estadual,
      'inscricao_municipal', e.inscricao_municipal, 'regime_tributario', e.regime_tributario,
      'email', e.email, 'telefone', e.telefone, 'logradouro', e.endereco, 'numero', e.numero,
      'complemento', e.complemento, 'bairro', e.bairro, 'cep', e.cep, 'municipio', e.cidade,
      'codigo_municipio', e.codigo_municipio_ibge, 'uf', e.uf
    ),
    'destinatario', jsonb_build_object(
      'nome', coalesce(pc.nome_completo,pf.nome,p.cliente_nome_balcao),
      'cpf_cnpj', pc.fiscal_cpf_cnpj, 'inscricao_estadual', pc.fiscal_inscricao_estadual,
      'indicador_ie', pc.fiscal_indicador_ie, 'email', u.email,
      'telefone', coalesce(pc.telefone,pf.telefone,p.cliente_telefone_balcao),
      'logradouro', pc.endereco_rua, 'numero', pc.endereco_numero,
      'complemento', pc.endereco_complemento, 'bairro', pc.bairro,
      'municipio', pc.regiao_df, 'codigo_municipio', pc.fiscal_codigo_municipio_ibge,
      'uf', pc.endereco_uf, 'cep', pc.fiscal_cep
    ),
    'produtos_fiscais', coalesce((
      select jsonb_object_agg(prod.id::text, jsonb_build_object(
        'ncm',prod.fiscal_ncm,'cest',prod.fiscal_cest,'cfop',prod.fiscal_cfop,
        'cst',prod.fiscal_cst,'csosn',prod.fiscal_csosn,'origem',prod.fiscal_origem,
        'unidade',prod.fiscal_unidade,'gtin',prod.fiscal_gtin,
        'aliquota_icms',prod.fiscal_aliquota_icms,'extras',prod.fiscal_dados_extras
      ))
      from public.produtos prod
      where prod.id in (select nullif(item->>'id','')::bigint from jsonb_array_elements(p.itens) item)
    ), '{}'::jsonb)
  )
  from public.pedidos p
  join public.empresas e on e.principal and e.ativo
  left join public.perfis_clientes pc on pc.id=p.cliente_id
  left join public.perfis pf on pf.id=p.cliente_id
  left join auth.users u on u.id=p.cliente_id
  where p.id=p_pedido_id
$$;


ALTER FUNCTION private.montar_snapshot_documento_fiscal(p_pedido_id bigint) OWNER TO postgres;

--
-- Name: notificar_novo_pedido_admin(); Type: FUNCTION; Schema: private; Owner: postgres
--

CREATE FUNCTION private.notificar_novo_pedido_admin() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'vault', 'net', 'pg_temp'
    AS $$
declare
  v_secret text;
begin
  if new.plano_id is not null or new.pedido_origem_id is not null then
    return new;
  end if;

  begin
    select decrypted_secret
      into v_secret
      from vault.decrypted_secrets
     where name = 'viva_leve_push_cron';

    if nullif(v_secret, '') is not null then
      perform net.http_post(
        url := 'https://kdhdtdwayqdbkxbbpawm.supabase.co/functions/v1/dispatch-notifications',
        headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', v_secret),
        body := jsonb_build_object('tipo', 'novo_pedido', 'pedido_id', new.id),
        timeout_milliseconds := 5000
      );
    end if;
  exception when others then
    raise warning 'Falha ao enfileirar notificação do pedido %: %', new.id, sqlerrm;
  end;

  return new;
end;
$$;


ALTER FUNCTION private.notificar_novo_pedido_admin() OWNER TO postgres;

--
-- Name: registrar_criacao_documento_fiscal(); Type: FUNCTION; Schema: private; Owner: postgres
--

CREATE FUNCTION private.registrar_criacao_documento_fiscal() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  insert into public.fiscal_eventos(documento_fiscal_id,evento,ator_id,detalhes)
  values(new.id,'created',new.solicitado_por,jsonb_build_object('modo',(
    select modo from public.fiscal_configuracoes where id=new.configuracao_id
  ),'ambiente',new.ambiente,'tipo_documento',new.tipo_documento));
  return new;
end;
$$;


ALTER FUNCTION private.registrar_criacao_documento_fiscal() OWNER TO postgres;

--
-- Name: registrar_purchase_analytics(); Type: FUNCTION; Schema: private; Owner: postgres
--

CREATE FUNCTION private.registrar_purchase_analytics() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_consent boolean := false;
  v_valor numeric := round(coalesce(new.credito_valor_original, new.valor_total, new.total, 0), 2);
  v_original numeric := round(coalesce(new.subtotal_produtos, 0), 2);
  v_desconto_percentual numeric := round(coalesce(new.desconto_percentual, 0), 2);
  v_desconto_valor numeric := round(coalesce(new.desconto_valor, 0), 2);
  v_final_produtos numeric := greatest(round(coalesce(new.subtotal_produtos, 0) - coalesce(new.desconto_valor, 0), 2), 0);
  v_content_ids jsonb := '[]'::jsonb;
  v_content_names jsonb := '[]'::jsonb;
  v_num_items integer := 0;
begin
  if new.pedido_origem_id is not null
     or coalesce(new.tipo_venda, 'online') <> 'online'
     or coalesce(new.pagamento_status, '') <> 'approved'
     or (tg_op = 'UPDATE' and coalesce(old.pagamento_status, '') = 'approved') then
    return new;
  end if;

  if new.analytics_sessao_id is not null then
    select coalesce(meta_consent, false)
      into v_consent
      from public.loja_acessos
     where sessao_id = new.analytics_sessao_id;
  end if;

  if jsonb_typeof(new.itens) = 'array' then
    select
      coalesce(jsonb_agg(distinct item->>'id') filter (where nullif(item->>'id', '') is not null), '[]'::jsonb),
      coalesce(jsonb_agg(distinct item->>'nome') filter (where nullif(item->>'nome', '') is not null), '[]'::jsonb),
      coalesce(sum(greatest(coalesce(nullif(item->>'quantidade', '')::integer, 1), 1)), 0)::integer
      into v_content_ids, v_content_names, v_num_items
      from jsonb_array_elements(new.itens) item;
  end if;

  insert into public.loja_eventos (
    event_name, sessao_id, user_id, pedido_id, pagina, origem, propriedades, ocorrido_em
  ) values (
    'purchase', new.analytics_sessao_id, new.cliente_id, new.id,
    '/pagamento/sucesso', 'server',
    jsonb_build_object(
      'value', v_valor,
      'currency', 'BRL',
      'content_ids', v_content_ids,
      'content_name', v_content_names,
      'content_type', 'product',
      'num_items', v_num_items,
      'payment_method', new.meio_pagamento,
      'original_price', v_original,
      'discount_percent', v_desconto_percentual,
      'final_price', v_final_produtos,
      'discount_campaign', case
        when new.cupom_id is not null and v_desconto_percentual > 0 then 'user_coupon'
        when v_desconto_percentual > 0 then 'dia_d'
        else 'none'
      end,
      'discount_coupon_id', new.cupom_id,
      'has_discount', v_desconto_valor > 0,
      'meta_consent', v_consent
    ),
    coalesce(new.pago_em, now())
  ) on conflict do nothing;

  return new;
end;
$$;


ALTER FUNCTION private.registrar_purchase_analytics() OWNER TO postgres;

--
-- Name: admin_salvar_perfis_usuario(uuid, uuid, text, text, text, text[]); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.admin_salvar_perfis_usuario(p_ator_id uuid, p_usuario_id uuid, p_nome text, p_telefone text, p_observacoes text, p_perfis text[]) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_email text;
begin
  perform pg_advisory_xact_lock(hashtext('viva_leve_gestao_usuarios'));
  if p_ator_id is null or not exists (
    select 1 from auth.users u
    join public.admin_usuario_roles r on lower(r.email) = lower(u.email)
    where u.id = p_ator_id and r.role = 'admin' and r.ativo
  ) then
    raise exception 'Acesso restrito a administradores.' using errcode = '42501';
  end if;

  if p_perfis is null or cardinality(p_perfis) = 0
     or cardinality(p_perfis) > 4 or array_position(p_perfis, null) is not null
     or not p_perfis <@ array['student', 'admin', 'trainer', 'delivery']::text[]
     or ('student' = any(p_perfis) and cardinality(p_perfis) > 1) then
    raise exception 'Perfis de acesso invalidos.' using errcode = '22023';
  end if;
  if length(btrim(coalesce(p_nome, ''))) < 2 or length(p_nome) > 160
     or length(coalesce(p_telefone, '')) > 30 or length(coalesce(p_observacoes, '')) > 2000 then
    raise exception 'Dados de cadastro invalidos.' using errcode = '22023';
  end if;
  if p_ator_id = p_usuario_id and not 'admin' = any(p_perfis) then
    raise exception 'Voce nao pode remover o proprio acesso administrativo.' using errcode = '42501';
  end if;

  select lower(email) into v_email from auth.users where id = p_usuario_id for update;
  if not found or v_email is null then
    raise exception 'Usuario nao encontrado.' using errcode = 'P0002';
  end if;

  insert into public.perfis (id, nome, telefone)
  values (p_usuario_id, btrim(p_nome), btrim(coalesce(p_telefone, '')))
  on conflict (id) do update set nome = excluded.nome, telefone = excluded.telefone;

  -- Preserve address, nutritional goals and the customer's other profile fields.
  update public.perfis_clientes
  set nome_completo = btrim(p_nome), telefone = btrim(coalesce(p_telefone, ''))
  where id = p_usuario_id;

  insert into public.admin_usuario_roles (email, role, nome, telefone, observacoes, user_id, ativo, atualizado_em)
  select v_email, role, btrim(p_nome), nullif(btrim(p_telefone), ''),
    nullif(btrim(p_observacoes), ''), p_usuario_id, true, now()
  from (select distinct unnest(p_perfis) as role) selected
  where role <> 'student'
  on conflict (email, role) do update
  set nome = excluded.nome, telefone = excluded.telefone, observacoes = excluded.observacoes,
      user_id = excluded.user_id, ativo = true, atualizado_em = now();

  update public.admin_usuario_roles
  set ativo = false, atualizado_em = now()
  where lower(email) = v_email and role in ('admin', 'trainer', 'delivery')
    and not role = any(p_perfis);
end;
$$;


ALTER FUNCTION public.admin_salvar_perfis_usuario(p_ator_id uuid, p_usuario_id uuid, p_nome text, p_telefone text, p_observacoes text, p_perfis text[]) OWNER TO postgres;

--
-- Name: aplicar_credito_pedido(text, text, uuid, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.aplicar_credito_pedido(p_pedido_id text, p_chave text, p_cliente_id uuid, p_cliente_email text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_pedido public.pedidos%rowtype;
  v_credito public.creditos_pagamento%rowtype;
  v_movimento public.creditos_pagamento_movimentos%rowtype;
  v_disponivel numeric(12, 2);
  v_aplicado numeric(12, 2);
  v_restante numeric(12, 2);
  v_item jsonb;
  v_produto_id integer;
  v_quantidade integer;
begin
  select * into v_pedido
  from public.pedidos
  where id::text = p_pedido_id
  for update;

  if not found or v_pedido.cliente_id is distinct from p_cliente_id then
    raise exception 'Pedido não encontrado para este usuário.';
  end if;
  if v_pedido.plano_id is not null then raise exception 'Pague apenas o pedido principal do plano.'; end if;
  if exists(select 1 from public.planos_marmitas where pedido_id=v_pedido.id and status='Cancelado') then raise exception 'Pedido com plano cancelado. Contate a administração.'; end if;

  if v_pedido.meio_pagamento='voucher_presencial' and v_pedido.checkout_idempotencia is not null then
    raise exception 'Voucher presencial não pode ser combinado com chave de crédito. Escolha pagar pelo aplicativo.';
  end if;
  if v_pedido.status='Cancelado' then raise exception 'Pedido cancelado.'; end if;
  if v_pedido.pagamento_status = 'approved' then
    raise exception 'Este pedido já foi pago.';
  end if;
  if v_pedido.credito_pagamento_id is not null and v_pedido.credito_status in ('reservado', 'consumido') then
    raise exception 'Este pedido já possui uma chave de crédito aplicada.';
  end if;
  if round(v_pedido.valor_total, 2) <= 0 then
    raise exception 'O pedido não possui valor para abatimento.';
  end if;

  select * into v_credito
  from public.creditos_pagamento
  where upper(btrim(chave)) = upper(btrim(p_chave))
  for update;

  if not found then
    raise exception 'Chave de crédito não encontrada.';
  end if;

  for v_movimento in
    select *
    from public.creditos_pagamento_movimentos
    where credito_id = v_credito.id
      and status = 'reservado'
      and expira_em <= now()
    for update
  loop
    update public.pedidos
       set valor_total = coalesce(credito_valor_original, valor_total),
           credito_status = 'liberado',
           credito_pagamento_id = null,
           credito_valor_aplicado = 0,
           credito_valor_original = null,
           updated_at = timezone('utc'::text, now())
     where id = v_movimento.pedido_id
       and credito_status = 'reservado';

    update public.creditos_pagamento_movimentos
       set status = 'liberado', atualizado_em = now()
     where id = v_movimento.id;

    v_credito.valor_reservado := greatest(v_credito.valor_reservado - v_movimento.valor, 0);
  end loop;

  update public.creditos_pagamento
     set valor_reservado = v_credito.valor_reservado
   where id = v_credito.id;

  if not v_credito.ativo then
    raise exception 'Esta chave de crédito está inativa.';
  end if;
  if v_credito.email_restricao is not null
     and lower(btrim(v_credito.email_restricao)) <> lower(btrim(coalesce(p_cliente_email, ''))) then
    raise exception 'Esta chave de crédito pertence a outro usuário.';
  end if;

  v_disponivel := greatest(round(v_credito.valor_disponivel - v_credito.valor_reservado, 2), 0);
  if v_disponivel <= 0 then
    raise exception 'Esta chave de crédito não possui saldo disponível.';
  end if;

  v_aplicado := least(v_disponivel, round(v_pedido.valor_total, 2));
  v_restante := round(v_pedido.valor_total - v_aplicado, 2);

  if v_restante <= 0 then
    for v_item in
      select value from jsonb_array_elements(coalesce(v_pedido.itens::jsonb, '[]'::jsonb))
    loop
      v_produto_id := nullif(v_item ->> 'id', '')::integer;
      v_quantidade := greatest(coalesce(nullif(v_item ->> 'quantidade', '')::integer, 0), 0);
      if v_produto_id is not null and v_quantidade > 0 and exists(select 1 from public.produtos where id=v_produto_id and tipo_produto<>'kit') then
        update public.produtos
           set estoque = estoque - v_quantidade
         where id = v_produto_id and estoque >= v_quantidade;
        if not found then
          raise exception 'Estoque insuficiente para o produto %.', v_produto_id;
        end if;
      end if;
    end loop;

    update public.creditos_pagamento
       set valor_disponivel = round(valor_disponivel - v_aplicado, 2),
           ativo = case when round(valor_disponivel - v_aplicado, 2) <= 0 then false else ativo end,
           atualizado_em = current_timestamp
     where id = v_credito.id;

    update public.pedidos
       set credito_pagamento_id = v_credito.id,
           credito_valor_aplicado = v_aplicado,
           credito_valor_original = v_pedido.valor_total,
           credito_status = 'consumido',
           valor_total = 0,
           meio_pagamento = 'credito',
           pagamento_status = 'approved',
           status = 'Em Preparo',
           updated_at = timezone('utc'::text, now())
     where id = v_pedido.id;

    insert into public.creditos_pagamento_movimentos (credito_id, pedido_id, valor, status)
    values (v_credito.id, v_pedido.id, v_aplicado, 'consumido');
  else
    update public.creditos_pagamento
       set valor_reservado = round(valor_reservado + v_aplicado, 2),
           atualizado_em = current_timestamp
     where id = v_credito.id;

    update public.pedidos
       set credito_pagamento_id = v_credito.id,
           credito_valor_aplicado = v_aplicado,
           credito_valor_original = v_pedido.valor_total,
           credito_status = 'reservado',
           valor_total = v_restante,
           updated_at = timezone('utc'::text, now())
     where id = v_pedido.id;

    insert into public.creditos_pagamento_movimentos (credito_id, pedido_id, valor, status, expira_em)
    values (v_credito.id, v_pedido.id, v_aplicado, 'reservado', now() + interval '24 hours');
  end if;

  return jsonb_build_object(
    'credito_id', v_credito.id,
    'valor_aplicado', v_aplicado,
    'valor_restante', greatest(v_restante, 0),
    'quitado', v_restante <= 0
  );
end;
$$;


ALTER FUNCTION public.aplicar_credito_pedido(p_pedido_id text, p_chave text, p_cliente_id uuid, p_cliente_email text) OWNER TO postgres;

--
-- Name: assign_trainer_plan(uuid, text[]); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.assign_trainer_plan(target_template_id uuid, target_emails text[]) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'auth', 'pg_temp'
    AS $$
declare current_user_id uuid:=auth.uid(); requested_email text; found_user record; trainer_display_name text; assigned_emails text[]:=array[]::text[]; missing_emails text[]:=array[]::text[];
begin
 if current_user_id is null or not public.can_manage_training() then raise exception 'Acesso restrito a treinadores e administradores.'; end if;
 if not exists(select 1 from public.trainer_plan_templates t where t.id=target_template_id and t.status='published' and (t.trainer_id=current_user_id or public.is_viva_leve_admin())) then raise exception 'Plano não encontrado, não publicado ou sem permissão.'; end if;
 select coalesce(nullif(max(r.nome) filter(where r.nome<>''),''),nullif(auth.jwt()->>'email',''),'Treinador') into trainer_display_name from public.admin_usuario_roles r where lower(r.email)=lower(coalesce(auth.jwt()->>'email','')) and r.ativo=true;
 foreach requested_email in array coalesce(target_emails,array[]::text[]) loop
  requested_email:=lower(btrim(requested_email));
  select u.id,u.email into found_user from auth.users u where lower(u.email)=requested_email and not exists(select 1 from public.admin_usuario_roles r where lower(r.email)=requested_email and r.ativo=true) limit 1;
  if found_user.id is null then missing_emails:=array_append(missing_emails,requested_email);
  else
   if exists(select 1 from public.trainer_plan_assignments a where a.template_id=target_template_id and a.student_id=found_user.id and a.status='pending') then
    update public.trainer_plan_assignments set sent_at=now(),trainer_name=trainer_display_name,student_email=found_user.email where template_id=target_template_id and student_id=found_user.id and status='pending';
   else insert into public.trainer_plan_assignments(template_id,trainer_id,trainer_name,student_id,student_email) values(target_template_id,current_user_id,trainer_display_name,found_user.id,found_user.email); end if;
   assigned_emails:=array_append(assigned_emails,found_user.email);
  end if;
 end loop;
 return jsonb_build_object('assigned',to_jsonb(assigned_emails),'not_found',to_jsonb(missing_emails));
end; $$;


ALTER FUNCTION public.assign_trainer_plan(target_template_id uuid, target_emails text[]) OWNER TO postgres;

--
-- Name: ativar_plano_voucher_operacional(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.ativar_plano_voucher_operacional() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if exists (
    select 1 from public.pedidos
     where id = new.pedido_id and meio_pagamento = 'voucher_presencial'
  ) then
    new.status := 'Ativo';
  end if;
  return new;
end;
$$;


ALTER FUNCTION public.ativar_plano_voucher_operacional() OWNER TO postgres;

--
-- Name: atribuir_entregador_pedido(bigint, uuid, text, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.atribuir_entregador_pedido(p_pedido_id bigint, p_entregador_id uuid, p_observacoes text DEFAULT NULL::text, p_janela text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_pedido public.pedidos%rowtype;
begin
  if not public.is_viva_leve_admin() then
    raise exception 'Acesso restrito a administradores.' using errcode = '42501';
  end if;

  select * into v_pedido from public.pedidos where id = p_pedido_id for update;
  if not found then raise exception 'Pedido não encontrado.' using errcode = 'P0002'; end if;
  if v_pedido.status = 'Entregue' then raise exception 'Pedido já entregue não pode ser reatribuído.'; end if;

  if p_entregador_id is not null and not exists (
    select 1
    from auth.users users
    join public.admin_usuario_roles roles on lower(roles.email) = lower(users.email)
    where users.id = p_entregador_id and roles.role = 'delivery' and roles.ativo = true
  ) then
    raise exception 'Entregador ativo não encontrado.' using errcode = 'P0002';
  end if;

  update public.pedidos
  set entregador_id = p_entregador_id,
      entrega_atribuida_em = case when p_entregador_id is null then null else now() end,
      entrega_observacoes = nullif(trim(p_observacoes), ''),
      entrega_janela = nullif(trim(p_janela), ''),
      status = case
        when p_entregador_id is null and status = 'Saiu para Entrega' then 'Em Preparo'
        else status
      end,
      updated_at = now()
  where id = p_pedido_id;
end;
$$;


ALTER FUNCTION public.atribuir_entregador_pedido(p_pedido_id bigint, p_entregador_id uuid, p_observacoes text, p_janela text) OWNER TO postgres;

--
-- Name: atualizar_saldo_status_plano(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.atualizar_saldo_status_plano() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  p record;
  entregues integer;
begin
  if new.plano_id is not null and new.status is distinct from old.status then
    perform 1 from public.planos_marmitas where id = new.plano_id for update;
    select coalesce(sum((item->>'quantidade')::integer), 0)
      into entregues
      from public.pedidos entrega
      cross join lateral jsonb_array_elements(entrega.itens) item
     where entrega.plano_id = new.plano_id
       and entrega.status = 'Entregue';

    update public.planos_marmitas
       set status = 'Concluído'
     where id = new.plano_id
       and total_marmitas = entregues
       and status <> 'Cancelado';

    if exists (
         select 1 from public.planos_marmitas plano where plano.pedido_id = new.pedido_origem_id
       )
       and not exists (
         select 1
           from public.planos_marmitas plano
          where plano.pedido_id = new.pedido_origem_id
            and plano.status <> 'Concluído'
       )
       and not exists (
         select 1
           from public.pedidos entrega
          where entrega.pedido_origem_id = new.pedido_origem_id
            and entrega.status <> 'Entregue'
       ) then
      update public.pedidos pedido
         set status = 'Entregue', updated_at = now()
       where pedido.id = new.pedido_origem_id
         and pedido.somente_planos
         and pedido.status not in ('Entregue', 'Cancelado');
    end if;

    insert into public.planos_marmitas_historico
      (plano_id, pedido_entrega_id, evento, detalhes, ator_id)
    values
      (new.plano_id, new.id, 'status_entrega', jsonb_build_object('anterior', old.status, 'novo', new.status, 'entregues', entregues), auth.uid());
  end if;

  if new.plano_id is null and new.pagamento_status is distinct from old.pagamento_status then
    for p in select id from public.planos_marmitas where pedido_id = new.id loop
      update public.planos_marmitas
         set status = case
           when new.pagamento_status = 'approved' then 'Ativo'
           when new.pagamento_status in ('refunded', 'charged_back', 'cancelled') then 'Suspenso'
           else 'Aguardando pagamento'
         end
       where id = p.id
         and status not in ('Cancelado', 'Concluído', 'Suspenso');
      insert into public.planos_marmitas_historico (plano_id, evento, detalhes, ator_id)
      values (p.id, 'pagamento', jsonb_build_object('status', new.pagamento_status, 'meio', new.meio_pagamento, 'valor', new.valor_total), auth.uid());
    end loop;
  end if;

  if new.plano_id is null and new.status = 'Cancelado' and old.status is distinct from new.status then
    update public.planos_marmitas set status = 'Cancelado' where pedido_id = new.id and status <> 'Concluído';
    update public.pedidos set status = 'Cancelado' where pedido_origem_id = new.id and status not in ('Entregue', 'Cancelado');
  end if;
  return new;
end;
$$;


ALTER FUNCTION public.atualizar_saldo_status_plano() OWNER TO postgres;

--
-- Name: atualizar_updated_at_empresa(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.atualizar_updated_at_empresa() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  new.updated_at := now();
  return new;
end;
$$;


ALTER FUNCTION public.atualizar_updated_at_empresa() OWNER TO postgres;

--
-- Name: auditar_pedido_entrega(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.auditar_pedido_entrega() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_evento text;
  v_ator_tipo text;
begin
  if old.entregador_id is distinct from new.entregador_id then
    v_evento := case
      when old.entregador_id is null and new.entregador_id is not null then 'atribuido'
      when old.entregador_id is not null and new.entregador_id is null then 'atribuicao_removida'
      else 'reatribuido'
    end;
    insert into public.entregas_historico (
      pedido_id, evento, status_anterior, status_novo, entregador_anterior_id,
      entregador_novo_id, ator_id, ator_tipo
    ) values (
      new.id, v_evento, old.status, new.status, old.entregador_id,
      new.entregador_id, auth.uid(), public.entrega_ator_tipo()
    );
  end if;

  if old.status is distinct from new.status
     and (old.status = 'Saiu para Entrega' or new.status in ('Saiu para Entrega', 'Entregue')) then
    v_evento := case
      when new.status = 'Saiu para Entrega' then 'saiu_para_entrega'
      when new.status = 'Entregue' then 'entregue'
      else 'status_alterado'
    end;
    v_ator_tipo := case
      when new.status = 'Entregue' and new.entrega_metodo_confirmacao = 'cliente' then 'client'
      when new.status = 'Entregue' and new.entrega_metodo_confirmacao = 'codigo_entregador' then 'delivery'
      else public.entrega_ator_tipo()
    end;
    insert into public.entregas_historico (
      pedido_id, evento, status_anterior, status_novo, entregador_anterior_id,
      entregador_novo_id, ator_id, ator_tipo, metodo_confirmacao
    ) values (
      new.id, v_evento, old.status, new.status, old.entregador_id,
      new.entregador_id, auth.uid(), v_ator_tipo, new.entrega_metodo_confirmacao
    );
  end if;
  return new;
end;
$$;


ALTER FUNCTION public.auditar_pedido_entrega() OWNER TO postgres;

--
-- Name: baixar_estoque_entrega_plano(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.baixar_estoque_entrega_plano() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v_item record; v_reservado integer;
begin
  if new.plano_id is not null and new.status='Cancelado' and new.status is distinct from old.status and not old.plano_estoque_baixado then
    perform public.liberar_reserva_estoque_kit_entrega(new.id);
  end if;
  if new.plano_id is not null and not old.plano_estoque_baixado
     and new.status in ('Em Preparo','Pronta','Saiu para Entrega','Entregue') then
    for v_item in
      select (item->>'id')::bigint produto_id, sum((item->>'quantidade')::integer)::integer quantidade
      from jsonb_array_elements(new.itens) item group by 1 order by 1
    loop
      select coalesce(sum(quantidade),0)::integer into v_reservado
      from public.estoque_reservas_kit
      where pedido_entrega_id=new.id and produto_id=v_item.produto_id and status='reservado';
      if v_reservado>0 then
        if v_reservado<>v_item.quantidade then raise exception 'A reserva do produto % não corresponde à entrega.',v_item.produto_id; end if;
        update public.produtos set estoque=estoque-v_item.quantidade, estoque_reservado=estoque_reservado-v_item.quantidade
        where id=v_item.produto_id and estoque>=v_item.quantidade and estoque_reservado>=v_item.quantidade;
        if not found then raise exception 'Estoque reservado inconsistente para preparar o produto %.',v_item.produto_id; end if;
        update public.estoque_reservas_kit set status='consumido',atualizado_em=now()
        where pedido_entrega_id=new.id and produto_id=v_item.produto_id and status='reservado';
      else
        update public.produtos set estoque=estoque-v_item.quantidade
        where id=v_item.produto_id and estoque-estoque_reservado>=v_item.quantidade;
        if not found then raise exception 'Estoque disponível insuficiente para preparar o produto %.',v_item.produto_id; end if;
      end if;
    end loop;
    new.plano_estoque_baixado:=true;
  end if;
  return new;
end;
$$;


ALTER FUNCTION public.baixar_estoque_entrega_plano() OWNER TO postgres;

--
-- Name: bootstrap_push_secrets(text, text, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.bootstrap_push_secrets(p_public text, p_private text, p_cron text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'vault', 'pg_temp'
    AS $$
begin
  if not exists(select 1 from vault.secrets where name='viva_leve_vapid_public') then
    perform vault.create_secret(p_public,'viva_leve_vapid_public','Chave pública VAPID das notificações Viva Leve',null);
  end if;
  if not exists(select 1 from vault.secrets where name='viva_leve_vapid_private') then
    perform vault.create_secret(p_private,'viva_leve_vapid_private','Chave privada VAPID das notificações Viva Leve',null);
  end if;
  if not exists(select 1 from vault.secrets where name='viva_leve_push_cron') then
    perform vault.create_secret(p_cron,'viva_leve_push_cron','Autenticação interna do disparador de notificações',null);
  end if;
end;
$$;


ALTER FUNCTION public.bootstrap_push_secrets(p_public text, p_private text, p_cron text) OWNER TO postgres;

--
-- Name: can_manage_training(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.can_manage_training() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$ select public.is_viva_leve_admin() or public.is_viva_leve_trainer(); $$;


ALTER FUNCTION public.can_manage_training() OWNER TO postgres;

--
-- Name: cancelar_lancamento_financeiro(uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.cancelar_lancamento_financeiro(p_lancamento_id uuid) RETURNS void
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  if not public.is_viva_leve_admin() then
    raise exception 'Acesso restrito a administradores.' using errcode = '42501';
  end if;

  update public.financeiro_parcelas
  set status = 'cancelado', data_pagamento = null, pago_por = null
  where lancamento_id = p_lancamento_id and status = 'pendente';

  update public.financeiro_lancamentos
  set status = 'cancelado'
  where id = p_lancamento_id and status <> 'cancelado';
end;
$$;


ALTER FUNCTION public.cancelar_lancamento_financeiro(p_lancamento_id uuid) OWNER TO postgres;

--
-- Name: cancelar_pedido_nao_pago_admin(bigint, text, jsonb); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.cancelar_pedido_nao_pago_admin(p_pedido_id bigint, p_motivo text, p_gateway_result jsonb DEFAULT '{}'::jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v public.pedidos%rowtype; v_admin uuid:=auth.uid(); v_motivo text:=nullif(btrim(p_motivo),'');
begin
  if v_admin is null or not public.is_viva_leve_admin() then raise exception 'Apenas administradores podem cancelar pedidos.' using errcode='42501'; end if;
  if v_motivo is null or char_length(v_motivo) not between 3 and 500 then raise exception 'Informe um motivo entre 3 e 500 caracteres.' using errcode='22023'; end if;
  select * into v from public.pedidos where id=p_pedido_id for update;
  if not found then raise exception 'Pedido não encontrado.' using errcode='P0002'; end if;
  if v.plano_id is not null or v.pedido_origem_id is not null then raise exception 'Cancele o pedido principal, não uma entrega do kit.' using errcode='22023'; end if;
  if v.cancelado_admin_em is not null or lower(btrim(coalesce(v.status,'')))='cancelado' then return jsonb_build_object('ok',true,'already_cancelled',true,'pedido_id',v.id); end if;
  if v.pago_em is not null or lower(btrim(coalesce(v.pagamento_status,''))) in ('approved','paid','pago','balcao') then raise exception 'Pedido pago não pode ser cancelado por esta ação.' using errcode='23514'; end if;
  if not (lower(btrim(coalesce(v.status,''))) in ('pendente','aguardando pagamento','pagamento recusado')
      or (v.checkout_idempotencia is not null and v.meio_pagamento='voucher_presencial')) then
    raise exception 'Somente pedidos sem pagamento confirmado podem ser cancelados.' using errcode='23514';
  end if;
  if v.credito_status='reservado' then perform public.liberar_credito_pedido(v.id::text,null); end if;
  update public.pedidos set status='Cancelado',pagamento_status=case when pagamento_status is null then null else 'cancelled' end,
    cancelado_admin_em=now(),cancelado_admin_por=v_admin,cancelamento_admin_motivo=v_motivo,
    cancelamento_gateway=coalesce(p_gateway_result,'{}'::jsonb),entregador_id=null,entrega_atribuida_em=null,updated_at=now()
  where id=v.id;
  return jsonb_build_object('ok',true,'already_cancelled',false,'pedido_id',v.id);
end;
$$;


ALTER FUNCTION public.cancelar_pedido_nao_pago_admin(p_pedido_id bigint, p_motivo text, p_gateway_result jsonb) OWNER TO postgres;

--
-- Name: canonicalizar_regiao_perfil(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.canonicalizar_regiao_perfil() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_regiao record;
begin
  new.regiao_df := nullif(btrim(new.regiao_df), '');
  new.endereco_uf := upper(nullif(btrim(new.endereco_uf), ''));
  if new.regiao_df is null then return new; end if;

  select regiao, uf
    into v_regiao
    from public.regioes_atendimento
   where status = 'ativa'
     and public.normalizar_regiao_atendimento(regiao)
         = public.normalizar_regiao_atendimento(new.regiao_df)
     and (new.endereco_uf is null or uf = new.endereco_uf)
   order by regiao
   limit 1;

  if found then
    new.regiao_df := v_regiao.regiao;
    new.endereco_uf := v_regiao.uf;
  else
    raise exception 'Selecione uma região e UF ativas para entrega.';
  end if;
  return new;
end;
$$;


ALTER FUNCTION public.canonicalizar_regiao_perfil() OWNER TO postgres;

--
-- Name: claim_due_notification_schedules(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.claim_due_notification_schedules() RETURNS TABLE(id uuid, titulo text, mensagem text, referencia_data date)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v_agora_local timestamp := timezone('America/Sao_Paulo',now());
begin
  return query
  with devidas as (
    select n.id
      from public.notification_schedules n
     where n.ativa
       and ((n.tipo='unica' and n.agendada_para<=now() and n.ultima_execucao_em is null)
         or (n.tipo='semanal'
             and n.dia_semana=extract(dow from v_agora_local)::int
             and n.hora<=v_agora_local::time
             and (n.ultima_execucao_em is null or timezone('America/Sao_Paulo',n.ultima_execucao_em)::date<v_agora_local::date)))
     for update skip locked
  ), atualizadas as (
    update public.notification_schedules n
       set ultima_execucao_em=now(),
           ativa=case when n.tipo='unica' then false else n.ativa end
      from devidas d where n.id=d.id
      returning n.id,n.titulo,n.mensagem
  )
  select a.id,a.titulo,a.mensagem,v_agora_local::date from atualizadas a;
end;
$$;


ALTER FUNCTION public.claim_due_notification_schedules() OWNER TO postgres;

--
-- Name: completar_uf_endereco_pedido(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.completar_uf_endereco_pedido() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $_$
declare
  v_uf text;
begin
  if new.cliente_id is null or nullif(btrim(new.endereco_entrega), '') is null then
    return new;
  end if;

  select endereco_uf into v_uf
    from public.perfis_clientes
   where id = new.cliente_id;

  if v_uf is not null
     and btrim(new.endereco_entrega) !~* ('(^|[, -])' || v_uf || '$') then
    new.endereco_entrega := btrim(new.endereco_entrega) || ', ' || v_uf;
  end if;
  return new;
end;
$_$;


ALTER FUNCTION public.completar_uf_endereco_pedido() OWNER TO postgres;

--
-- Name: confirmar_entrega_pelo_admin(bigint, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.confirmar_entrega_pelo_admin(p_pedido_id bigint, p_observacao text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_pedido public.pedidos%rowtype; v_raiz public.pedidos%rowtype;
  v_observacao text := 'Entrega confirmada via admin.';
  v_detalhe text := nullif(btrim(p_observacao), '');
begin
  if auth.uid() is null or not public.is_viva_leve_admin() then raise exception 'Acesso restrito a administradores.' using errcode='42501'; end if;
  select * into v_pedido from public.pedidos where id=p_pedido_id for update;
  if not found or v_pedido.somente_planos then raise exception 'Entrega não encontrada.' using errcode='P0002'; end if;
  if v_pedido.status='Entregue' then return jsonb_build_object('ok',false,'message','Esta entrega já foi confirmada.'); end if;
  if v_pedido.status='Cancelado' then return jsonb_build_object('ok',false,'message','Uma entrega cancelada não pode ser concluída.'); end if;
  if v_pedido.pedido_origem_id is not null then select * into v_raiz from public.pedidos where id=v_pedido.pedido_origem_id for update; else v_raiz:=v_pedido; end if;
  if v_raiz.status_pagamento_operacional='PAGAMENTO_NA_ENTREGA' then
    return jsonb_build_object('ok',false,'message','Confirme o pagamento na entrega antes de concluir.');
  end if;
  if v_raiz.status_pagamento_operacional not in ('PAGO','NAO_INFORMADO') then
    return jsonb_build_object('ok',false,'message','O pagamento ainda não permite concluir a entrega.');
  end if;
  if v_detalhe is not null then v_observacao:=v_observacao||' '||left(v_detalhe,1000); end if;
  update public.pedidos set status='Entregue',entregue_em=now(),entrega_metodo_confirmacao='administrador',
    entrega_confirmada_por=auth.uid(),entrega_codigo_utilizado_em=now(),
    entrega_observacoes=concat_ws(E'\n',nullif(btrim(entrega_observacoes),''),v_observacao),updated_at=now()
  where id=p_pedido_id and status not in ('Entregue','Cancelado');
  if not found then return jsonb_build_object('ok',false,'message','O status mudou. Atualize a tela e tente novamente.'); end if;
  return jsonb_build_object('ok',true,'message','Entrega confirmada via admin.');
end;
$$;


ALTER FUNCTION public.confirmar_entrega_pelo_admin(p_pedido_id bigint, p_observacao text) OWNER TO postgres;

--
-- Name: confirmar_entrega_pelo_cliente(bigint); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.confirmar_entrega_pelo_cliente(p_pedido_id bigint) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_pedido public.pedidos%rowtype;
begin
  select * into v_pedido from public.pedidos where id = p_pedido_id for update;
  if not found or v_pedido.cliente_id is distinct from auth.uid() then
    raise exception 'Pedido não encontrado.' using errcode = '42501';
  end if;
  if v_pedido.status = 'Entregue' then
    return jsonb_build_object('ok', false, 'message', 'Este pedido já foi confirmado como entregue.');
  end if;
  if v_pedido.status <> 'Saiu para Entrega' then
    return jsonb_build_object('ok', false, 'message', 'O pedido ainda não saiu para entrega.');
  end if;

  update public.pedidos
  set status = 'Entregue',
      entregue_em = now(),
      entrega_metodo_confirmacao = 'cliente',
      entrega_confirmada_por = auth.uid(),
      entrega_codigo_utilizado_em = now(),
      updated_at = now()
  where id = p_pedido_id and status = 'Saiu para Entrega';

  return jsonb_build_object('ok', true, 'message', 'Recebimento confirmado. Obrigado!');
end;
$$;


ALTER FUNCTION public.confirmar_entrega_pelo_cliente(p_pedido_id bigint) OWNER TO postgres;

--
-- Name: confirmar_entrega_por_codigo(bigint, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.confirmar_entrega_por_codigo(p_pedido_id bigint, p_codigo text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'private', 'pg_temp'
    AS $$
declare
  v_pedido public.pedidos%rowtype;
  v_hash bytea;
  v_tentativas integer;
begin
  if not public.is_viva_leve_delivery() then
    raise exception 'Acesso restrito a entregadores.' using errcode = '42501';
  end if;

  select * into v_pedido from public.pedidos where id = p_pedido_id for update;
  if not found or v_pedido.entregador_id is distinct from auth.uid() then
    raise exception 'Entrega não encontrada ou não atribuída a você.' using errcode = '42501';
  end if;
  if v_pedido.status = 'Entregue' or v_pedido.entrega_codigo_utilizado_em is not null then
    return jsonb_build_object('ok', false, 'message', 'Esta entrega já foi confirmada.');
  end if;
  if v_pedido.status <> 'Saiu para Entrega' or v_pedido.entrega_codigo_hash is null then
    return jsonb_build_object('ok', false, 'message', 'A entrega ainda não está em rota.');
  end if;
  if v_pedido.entrega_bloqueado_ate is not null and v_pedido.entrega_bloqueado_ate > now() then
    return jsonb_build_object('ok', false, 'message', 'Muitas tentativas. Aguarde 15 minutos e tente novamente.');
  end if;

  v_tentativas := case
    when v_pedido.entrega_bloqueado_ate is not null and v_pedido.entrega_bloqueado_ate <= now() then 0
    else v_pedido.entrega_tentativas_codigo
  end;
  v_hash := private.hash_codigo_entrega(trim(coalesce(p_codigo, '')), v_pedido.entrega_codigo_salt);

  if v_hash <> v_pedido.entrega_codigo_hash then
    v_tentativas := v_tentativas + 1;
    update public.pedidos
    set entrega_tentativas_codigo = v_tentativas,
        entrega_bloqueado_ate = case when v_tentativas >= 5 then now() + interval '15 minutes' else null end,
        updated_at = now()
    where id = p_pedido_id;
    insert into public.entregas_historico (
      pedido_id, evento, status_anterior, status_novo, entregador_anterior_id,
      entregador_novo_id, ator_id, ator_tipo, detalhes
    ) values (
      p_pedido_id, 'tentativa_codigo_invalido', v_pedido.status, v_pedido.status,
      v_pedido.entregador_id, v_pedido.entregador_id, auth.uid(), 'delivery',
      jsonb_build_object('tentativa', v_tentativas, 'bloqueado', v_tentativas >= 5)
    );
    return jsonb_build_object(
      'ok', false,
      'message', case when v_tentativas >= 5
        then 'Código inválido. Novas tentativas foram bloqueadas por 15 minutos.'
        else 'Código de confirmação inválido.' end
    );
  end if;

  update public.pedidos
  set status = 'Entregue',
      entregue_em = now(),
      entrega_metodo_confirmacao = 'codigo_entregador',
      entrega_confirmada_por = auth.uid(),
      entrega_codigo_utilizado_em = now(),
      updated_at = now()
  where id = p_pedido_id and status = 'Saiu para Entrega';

  return jsonb_build_object('ok', true, 'message', 'Entrega confirmada com sucesso.');
end;
$$;


ALTER FUNCTION public.confirmar_entrega_por_codigo(p_pedido_id bigint, p_codigo text) OWNER TO postgres;

--
-- Name: criar_documento_fiscal_manual(bigint, text, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.criar_documento_fiscal_manual(p_pedido_id bigint, p_tipo_documento text, p_administrador_id uuid) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'private', 'pg_temp'
    AS $$
declare v_pedido public.pedidos%rowtype; v_cfg public.fiscal_configuracoes%rowtype; v_id uuid;
begin
  if current_user <> 'postgres' and coalesce(auth.jwt()->>'role','') <> 'service_role' then raise exception 'Operacao exclusiva do backend.'; end if;
  if p_tipo_documento not in ('nfe','nfce') then raise exception 'Tipo de documento invalido.'; end if;
  select * into v_pedido from public.pedidos where id=p_pedido_id;
  if not found or v_pedido.pedido_origem_id is not null then raise exception 'Pedido elegivel nao encontrado.'; end if;
  if coalesce(v_pedido.pagamento_status,'') <> 'approved' then raise exception 'Somente pedidos com pagamento aprovado podem emitir documento fiscal.'; end if;
  if coalesce(v_pedido.status,'')='Cancelado' then raise exception 'Pedido cancelado nao pode emitir documento fiscal.'; end if;
  select fc.* into v_cfg from public.fiscal_configuracoes fc join public.empresas e on e.id=fc.empresa_id
   where e.principal and e.ativo and fc.ativo limit 1;
  if not found or v_cfg.modo='disabled' then raise exception 'Modulo fiscal desabilitado.'; end if;
  insert into public.documentos_fiscais(
    empresa_id,configuracao_id,pedido_id,provedor,tipo_documento,ambiente,valor_total,payload_snapshot,solicitado_por
  ) values (
    v_cfg.empresa_id,v_cfg.id,v_pedido.id,v_cfg.provedor,p_tipo_documento,v_cfg.ambiente,
    round(coalesce(v_pedido.credito_valor_original,v_pedido.valor_total,v_pedido.total,0),2),
    private.montar_snapshot_documento_fiscal(v_pedido.id),p_administrador_id
  ) on conflict (pedido_id,tipo_documento) do update set atualizado_em=public.documentos_fiscais.atualizado_em
  returning id into v_id;
  return v_id;
end;
$$;


ALTER FUNCTION public.criar_documento_fiscal_manual(p_pedido_id bigint, p_tipo_documento text, p_administrador_id uuid) OWNER TO postgres;

--
-- Name: criar_lancamento_financeiro(text, uuid, uuid, uuid, text, text, date, date, date, numeric, text, text, integer, text, text, text, boolean, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.criar_lancamento_financeiro(p_tipo text, p_categoria_id uuid, p_centro_custo_id uuid, p_fornecedor_id uuid, p_descricao text, p_numero_documento text, p_data_compra date, p_primeiro_vencimento date, p_data_pagamento date, p_valor_total numeric, p_forma_pagamento text, p_condicao_pagamento text, p_quantidade_parcelas integer, p_status text, p_observacoes text, p_anexo_path text, p_recorrente boolean DEFAULT false, p_frequencia_recorrencia text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare
  v_lancamento_id uuid;
  v_parcelas integer;
  v_total_centavos bigint;
  v_base_centavos bigint;
  v_resto bigint;
  v_valor_parcela numeric(14,2);
  v_indice integer;
  v_status_parcela text;
begin
  if not public.is_viva_leve_admin() then
    raise exception 'Acesso restrito a administradores.' using errcode = '42501';
  end if;

  if p_valor_total is null or p_valor_total <= 0 then
    raise exception 'O valor total deve ser maior que zero.' using errcode = '22023';
  end if;

  v_parcelas := case when p_condicao_pagamento = 'parcelado' then greatest(coalesce(p_quantidade_parcelas, 2), 2) else 1 end;
  v_status_parcela := case when p_status = 'pago' then 'pago' when p_status = 'cancelado' then 'cancelado' else 'pendente' end;

  insert into public.financeiro_lancamentos (
    tipo, categoria_id, centro_custo_id, fornecedor_id, descricao, numero_documento,
    data_compra, valor_total, forma_pagamento, condicao_pagamento, quantidade_parcelas,
    status, observacoes, anexo_path, recorrente, frequencia_recorrencia,
    proxima_recorrencia, criado_por
  ) values (
    p_tipo, p_categoria_id, p_centro_custo_id, p_fornecedor_id, trim(p_descricao), nullif(trim(p_numero_documento), ''),
    coalesce(p_data_compra, current_date), round(p_valor_total, 2), p_forma_pagamento,
    case when v_parcelas > 1 then 'parcelado' else 'avista' end, v_parcelas,
    v_status_parcela, nullif(trim(p_observacoes), ''), p_anexo_path,
    coalesce(p_recorrente, false), case when p_recorrente then p_frequencia_recorrencia else null end,
    case
      when p_recorrente and p_frequencia_recorrencia = 'semanal' then coalesce(p_primeiro_vencimento, p_data_compra, current_date) + 7
      when p_recorrente and p_frequencia_recorrencia = 'mensal' then (coalesce(p_primeiro_vencimento, p_data_compra, current_date) + interval '1 month')::date
      when p_recorrente and p_frequencia_recorrencia = 'anual' then (coalesce(p_primeiro_vencimento, p_data_compra, current_date) + interval '1 year')::date
      else null
    end,
    auth.uid()
  ) returning id into v_lancamento_id;

  v_total_centavos := round(p_valor_total * 100)::bigint;
  v_base_centavos := v_total_centavos / v_parcelas;
  v_resto := v_total_centavos % v_parcelas;

  for v_indice in 1..v_parcelas loop
    v_valor_parcela := (v_base_centavos + case when v_indice <= v_resto then 1 else 0 end)::numeric / 100;

    insert into public.financeiro_parcelas (
      lancamento_id, numero_parcela, total_parcelas, valor, data_vencimento,
      data_pagamento, forma_pagamento, status, pago_por
    ) values (
      v_lancamento_id, v_indice, v_parcelas, v_valor_parcela,
      (coalesce(p_primeiro_vencimento, p_data_compra, current_date) + make_interval(months => v_indice - 1))::date,
      case when v_status_parcela = 'pago' then coalesce(p_data_pagamento, current_date) else null end,
      p_forma_pagamento, v_status_parcela,
      case when v_status_parcela = 'pago' then auth.uid() else null end
    );
  end loop;

  return v_lancamento_id;
end;
$$;


ALTER FUNCTION public.criar_lancamento_financeiro(p_tipo text, p_categoria_id uuid, p_centro_custo_id uuid, p_fornecedor_id uuid, p_descricao text, p_numero_documento text, p_data_compra date, p_primeiro_vencimento date, p_data_pagamento date, p_valor_total numeric, p_forma_pagamento text, p_condicao_pagamento text, p_quantidade_parcelas integer, p_status text, p_observacoes text, p_anexo_path text, p_recorrente boolean, p_frequencia_recorrencia text) OWNER TO postgres;

--
-- Name: criar_pedido_com_planos(jsonb, text, text, uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.criar_pedido_com_planos(p_itens jsonb, p_metodo text, p_bandeira text, p_cupom_id uuid, p_idempotencia uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  uid uuid:=auth.uid(); cfg jsonb; loja jsonb; cli public.perfis_clientes%rowtype; pf public.perfis%rowtype;
  p public.produtos%rowtype; sabor public.produtos%rowtype; item jsonb; s jsonb; itens jsonb:='[]'; sabores jsonb; kits jsonb:='[]'; config_escolhida jsonb;
  restante jsonb; entrega_itens jsonb; k jsonb; pedido bigint; plano uuid; filho bigint;
  qtd int; n int; total_sabores int; unidades int; pos int; por_entrega int; entregas_escolhidas int; total_kit int; quota int; faltam int; data_inicial date;
  subtotal numeric(12,2):=0; frete numeric(12,2); desconto numeric:=0; valor numeric(12,2); cupom numeric;
  apenas boolean:=true; voucher_elegivel boolean:=false; kits_sabado boolean:=true; anterior public.pedidos%rowtype;
begin
  if uid is null then raise exception 'Faça login para comprar.' using errcode='42501'; end if;
  if p_idempotencia is null then raise exception 'Identificador da compra ausente.'; end if;
  perform pg_advisory_xact_lock(hashtextextended(uid::text||p_idempotencia::text,0));
  select * into anterior from public.pedidos where cliente_id=uid and checkout_idempotencia=p_idempotencia;
  if found then return jsonb_build_object('id',anterior.id,'valor_total',anterior.valor_total,'itens',anterior.itens); end if;
  select c.valor into cfg from public.app_config c where chave='planos_config';
  select c.valor into loja from public.app_config c where chave='loja_config';
  if cfg is null then raise exception 'Configuração dos planos indisponível.'; end if;
  if p_metodo not in ('pix','mercado_pago','cielo','voucher_presencial','credito') or p_metodo is null then raise exception 'Forma de pagamento inválida.'; end if;
  if p_metodo in ('pix','mercado_pago','cielo') and not coalesce((loja->'meios_pagamento'->>p_metodo)::boolean,true) then raise exception 'Meio de pagamento desativado.'; end if;
  if p_metodo='voucher_presencial' and not coalesce((cfg->'bandeiras'->>p_bandeira)::boolean,false) then raise exception 'Bandeira de Cartão Alimentação indisponível.'; end if;
  select * into cli from public.perfis_clientes where id=uid; select * into pf from public.perfis where id=uid;
  if nullif(trim(coalesce(cli.nome_completo,pf.nome,'')),'') is null or length(regexp_replace(coalesce(cli.telefone,pf.telefone,''),'[^0-9]','','g'))<10
    or nullif(trim(cli.endereco_rua),'') is null or nullif(trim(cli.endereco_numero),'') is null or nullif(trim(cli.bairro),'') is null or nullif(trim(cli.regiao_df),'') is null then raise exception 'Complete nome, telefone e endereço no perfil.'; end if;
  if not exists(select 1 from public.regioes_atendimento where public.normalizar_regiao_atendimento(regiao)=public.normalizar_regiao_atendimento(cli.regiao_df) and status='ativa') then raise exception 'Região não atendida.'; end if;
  if jsonb_typeof(p_itens) is distinct from 'array' or jsonb_array_length(p_itens) not between 1 and 50 then raise exception 'Carrinho inválido.'; end if;
  if (select count(distinct value->>'id') from jsonb_array_elements(p_itens))<>jsonb_array_length(p_itens) then raise exception 'Produtos duplicados no carrinho.'; end if;
  for item in select value from jsonb_array_elements(p_itens) loop
    select * into p from public.produtos where id=(item->>'id')::bigint for share; qtd:=(item->>'quantidade')::int;
    if not found or not p.ativo or p.preco<=0 or qtd is null or qtd not between 1 and 20 then raise exception 'Produto ou quantidade inválida.'; end if;
    if p.tipo_produto='kit' then
      sabores:='[]'; total_sabores:=0; unidades:=0; total_kit:=(p.plano_config->>'total_marmitas')::int;
      entregas_escolhidas:=coalesce((item->'plano'->>'entregas')::int,case when total_kit in (14,24) then 1 else (p.plano_config->>'entregas')::int end);
      if entregas_escolhidas is null or entregas_escolhidas <= 0 then
        raise exception 'Quantidade de entregas inválida para este kit.';
      end if;
      if not ((total_kit=14 and entregas_escolhidas in (1,2)) or (total_kit=24 and entregas_escolhidas in (1,2,4))
        or (total_kit not in (14,24) and entregas_escolhidas=(p.plano_config->>'entregas')::int))
        or total_kit%entregas_escolhidas<>0 then raise exception 'Quantidade de entregas inválida para este kit.'; end if;
      config_escolhida:=p.plano_config||jsonb_build_object('entregas',entregas_escolhidas,'marmitas_por_entrega',total_kit/entregas_escolhidas);
      if jsonb_typeof(item->'plano'->'sabores')<>'array' or item->'plano'->'sabores' is null then raise exception 'Escolha os sabores do plano.'; end if;
      for s in select value from jsonb_array_elements(item->'plano'->'sabores') loop
        select * into sabor from public.produtos where id=(s->>'id')::bigint for share; n:=(s->>'quantidade')::int;
        if not found or not sabor.ativo or not sabor.disponivel_kit or sabor.tipo_produto<>'avulso' or sabor.categoria::text<>'Marmitas' or n is null or n<1 then raise exception 'Sabor ou quantidade não elegível para kits.'; end if;
        if sabores @> jsonb_build_array(jsonb_build_object('id',sabor.id)) then raise exception 'Sabor repetido.'; end if;
        sabores:=sabores||jsonb_build_array(jsonb_build_object('id',sabor.id,'nome',sabor.nome,'quantidade',n)); total_sabores:=total_sabores+1; unidades:=unidades+n;
      end loop;
      if total_sabores not between (p.plano_config->>'sabores_min')::int and (p.plano_config->>'sabores_max')::int or unidades<>total_kit then raise exception 'Confira o total de marmitas e a quantidade de sabores do plano.'; end if;
      data_inicial:=(item->'plano'->>'primeira_data')::date;
      if data_inicial is null or data_inicial<(now() at time zone 'America/Sao_Paulo')::date+greatest(1,(cfg->>'antecedencia_dias')::int)
        or extract(dow from data_inicial)=0 or not cfg->'dias' @> jsonb_build_array(extract(dow from data_inicial)::int) or data_inicial>(now() at time zone 'America/Sao_Paulo')::date+180 then raise exception 'Primeira data de entrega indisponível.'; end if;
      voucher_elegivel:=true; kits_sabado:=kits_sabado and extract(dow from data_inicial)=6;
      kits:=kits||jsonb_build_array(jsonb_build_object('id',p.id,'nome',p.nome,'quantidade',qtd,'config',config_escolhida,'sabores',sabores,'primeira_data',data_inicial));
    else
      apenas:=false; if p.estoque<qtd then raise exception 'Estoque insuficiente para %.',p.nome; end if;
    end if;
    subtotal:=subtotal+round(p.preco*qtd,2);
    itens:=itens||jsonb_build_array(jsonb_build_object('id',p.id,'nome',p.nome,'descricao',p.descricao,'imagem_url',p.imagem_url,'preco',p.preco,'quantidade',qtd,'subtotal',round(p.preco*qtd,2),'tipo_produto',p.tipo_produto));
  end loop;
  if jsonb_array_length(kits)=0 then raise exception 'Este checkout exige ao menos um plano.'; end if;
  if p_metodo='voucher_presencial' and not voucher_elegivel then raise exception 'Cartão Alimentação exige que a sacola contenha um kit.'; end if;
  frete:=case when apenas and kits_sabado then 0 else coalesce((loja->>'taxa_entrega_padrao')::numeric,10) end;
  desconto:=case when subtotal>=300 then 10 else 0 end;
  if coalesce((loja->>'cupom_dia_d_ativo')::boolean,false) then desconto:=greatest(desconto,coalesce((loja->>'cupom_dia_d_percentual')::numeric,0)); end if;
  if p_cupom_id is not null then select percentual_desconto into cupom from public.cupons_desconto where id=p_cupom_id and cliente_id=uid and status='aberto' and data_validade>=now() for update; if not found then raise exception 'Cupom inválido ou expirado.'; end if; desconto:=greatest(desconto,cupom); end if;
  desconto:=least(100,greatest(0,desconto)); valor:=round(subtotal-round(subtotal*desconto/100,2)+frete,2);
  insert into public.pedidos(cliente_id,endereco_entrega,itens,valor_total,subtotal_produtos,valor_frete,desconto_percentual,desconto_valor,cupom_id,status,pagamento_status,meio_pagamento,voucher_bandeira,somente_planos,checkout_idempotencia)
  values(uid,concat_ws(', ',cli.endereco_rua,cli.endereco_numero,cli.endereco_complemento,cli.bairro,cli.regiao_df),itens,valor,subtotal,frete,desconto,round(subtotal*desconto/100,2),p_cupom_id,'Aguardando Pagamento','pending',p_metodo,case when p_metodo='voucher_presencial' then p_bandeira end,apenas,p_idempotencia) returning id into pedido;
  for k in select value from jsonb_array_elements(kits) loop
    for n in 1..(k->>'quantidade')::int loop
      insert into public.planos_marmitas(pedido_id,produto_id,cliente_id,nome,configuracao,sabores,total_marmitas,dia_semana)
      values(pedido,(k->>'id')::bigint,uid,k->>'nome',k->'config',k->'sabores',(k->'config'->>'total_marmitas')::int,extract(dow from (k->>'primeira_data')::date)) returning id into plano;
      restante:=k->'sabores'; por_entrega:=(k->'config'->>'marmitas_por_entrega')::int;
      for pos in 1..(k->'config'->>'entregas')::int loop
        entrega_itens:='[]'; faltam:=por_entrega;
        while faltam>0 loop
          for qtd in 0..jsonb_array_length(restante)-1 loop quota:=(restante->qtd->>'quantidade')::int; if quota>0 and faltam>0 then entrega_itens:=entrega_itens||jsonb_build_array(jsonb_build_object('id',(restante->qtd->>'id')::bigint,'nome',restante->qtd->>'nome','quantidade',1,'preco',0,'subtotal',0)); restante:=jsonb_set(restante,array[qtd::text,'quantidade'],to_jsonb(quota-1)); faltam:=faltam-1; end if; end loop;
        end loop;
        select jsonb_agg(jsonb_build_object('id',id,'nome',nome,'quantidade',t.qtd,'preco',0,'subtotal',0) order by id) into entrega_itens from (select (e->>'id')::bigint id,e->>'nome' nome,count(*) qtd from jsonb_array_elements(entrega_itens)e group by 1,2)t;
        insert into public.pedidos(cliente_id,endereco_entrega,itens,valor_total,status,pagamento_status,meio_pagamento,plano_id,pedido_origem_id,entrega_numero,entrega_prevista)
        select uid,endereco_entrega,entrega_itens,0,case when pos=1 and p_metodo='voucher_presencial' then 'Recebido' else 'Agendada' end,'vinculado',p_metodo,plano,pedido,pos,(k->>'primeira_data')::date+(pos-1)*(k->'config'->>'intervalo_dias')::int from public.pedidos where id=pedido returning id into filho;
      end loop;
      insert into public.planos_marmitas_historico(plano_id,evento,ator_id) values(plano,'contratado',uid);
    end loop;
  end loop;
  if valor=0 then
    for item in select value from jsonb_array_elements(itens) order by (value->>'id')::bigint loop if item->>'tipo_produto'='avulso' then update public.produtos set estoque=estoque-(item->>'quantidade')::int where id=(item->>'id')::bigint and ativo and estoque>=(item->>'quantidade')::int; if not found then raise exception 'Estoque insuficiente para %.',item->>'nome'; end if; end if; end loop;
    update public.pedidos set pagamento_status='approved',status='Recebido',meio_pagamento='isento' where id=pedido; perform public.finalizar_cupom_pedido(pedido::text);
  end if;
  return jsonb_build_object('id',pedido,'valor_total',valor,'itens',itens);
end;
$$;


ALTER FUNCTION public.criar_pedido_com_planos(p_itens jsonb, p_metodo text, p_bandeira text, p_cupom_id uuid, p_idempotencia uuid) OWNER TO postgres;

--
-- Name: entrega_ator_tipo(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.entrega_ator_tipo() RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select case
    when auth.uid() is null then 'system'
    when public.is_viva_leve_admin() then 'admin'
    when public.is_viva_leve_delivery() then 'delivery'
    else 'client'
  end;
$$;


ALTER FUNCTION public.entrega_ator_tipo() OWNER TO postgres;

--
-- Name: finalizar_credito_pedido(text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.finalizar_credito_pedido(p_pedido_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_pedido public.pedidos%rowtype;
  v_movimento public.creditos_pagamento_movimentos%rowtype;
begin
  select * into v_pedido from public.pedidos where id::text = p_pedido_id for update;
  if not found or v_pedido.credito_status <> 'reservado' then return; end if;

  select * into v_movimento
  from public.creditos_pagamento_movimentos
  where pedido_id = v_pedido.id and status = 'reservado'
  for update;
  if not found then return; end if;

  update public.creditos_pagamento
     set valor_disponivel = round(valor_disponivel - v_movimento.valor, 2),
         valor_reservado = greatest(round(valor_reservado - v_movimento.valor, 2), 0),
         ativo = case when round(valor_disponivel - v_movimento.valor, 2) <= 0 then false else ativo end,
         atualizado_em = current_timestamp
   where id = v_movimento.credito_id
     and valor_disponivel >= v_movimento.valor
     and valor_reservado >= v_movimento.valor;
  if not found then raise exception 'Saldo reservado da chave de crédito está inconsistente.'; end if;

  update public.creditos_pagamento_movimentos
     set status = 'consumido', atualizado_em = now(), expira_em = null
   where id = v_movimento.id;
  update public.pedidos
     set credito_status = 'consumido', updated_at = timezone('utc'::text, now())
   where id = v_pedido.id;
end;
$$;


ALTER FUNCTION public.finalizar_credito_pedido(p_pedido_id text) OWNER TO postgres;

--
-- Name: finalizar_cupom_pedido(text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.finalizar_cupom_pedido(p_pedido_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
  v_cupom_id uuid;
BEGIN
  SELECT cupom_id
    INTO v_cupom_id
    FROM public.pedidos
   WHERE id::text = p_pedido_id;

  IF v_cupom_id IS NULL THEN
    RETURN;
  END IF;

  UPDATE public.cupons_desconto
     SET status = 'finalizado',
         data_utilizacao = COALESCE(data_utilizacao, timezone('utc'::text, now()))
   WHERE id = v_cupom_id
     AND status = 'aberto';
END;
$$;


ALTER FUNCTION public.finalizar_cupom_pedido(p_pedido_id text) OWNER TO postgres;

--
-- Name: financeiro_atualizar_timestamp(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.financeiro_atualizar_timestamp() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  new.atualizado_em := now();
  return new;
end;
$$;


ALTER FUNCTION public.financeiro_atualizar_timestamp() OWNER TO postgres;

--
-- Name: financeiro_sincronizar_status_lancamento(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.financeiro_sincronizar_status_lancamento() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare
  v_lancamento uuid := coalesce(new.lancamento_id, old.lancamento_id);
  v_total integer;
  v_pagas integer;
  v_canceladas integer;
begin
  select count(*),
         count(*) filter (where status = 'pago'),
         count(*) filter (where status = 'cancelado')
    into v_total, v_pagas, v_canceladas
  from public.financeiro_parcelas
  where lancamento_id = v_lancamento;

  update public.financeiro_lancamentos
  set status = case
    when v_total > 0 and v_canceladas = v_total then 'cancelado'
    when v_total > 0 and v_pagas = v_total then 'pago'
    else 'pendente'
  end
  where id = v_lancamento;

  return coalesce(new, old);
end;
$$;


ALTER FUNCTION public.financeiro_sincronizar_status_lancamento() OWNER TO postgres;

--
-- Name: gerenciar_entrega_admin(bigint, text, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.gerenciar_entrega_admin(p_pedido_id bigint, p_acao text, p_observacao text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_entrega public.pedidos%rowtype;
  v_raiz public.pedidos%rowtype;
  v_novo_status text;
  v_obs text := nullif(btrim(p_observacao), '');
begin
  if auth.uid() is null or not public.is_viva_leve_admin() then
    raise exception 'Acesso restrito a administradores.' using errcode = '42501';
  end if;
  select * into v_entrega from public.pedidos where id = p_pedido_id for update;
  if not found or v_entrega.somente_planos then
    raise exception 'Entrega não encontrada.' using errcode = 'P0002';
  end if;
  if v_entrega.status in ('Entregue','Cancelado') then
    return jsonb_build_object('ok', false, 'message', 'Esta entrega já está encerrada.');
  end if;
  if v_entrega.pedido_origem_id is not null then
    select * into v_raiz from public.pedidos where id = v_entrega.pedido_origem_id for update;
  else
    v_raiz := v_entrega;
  end if;
  if p_acao in ('preparar','pronta','rota')
     and v_raiz.status_pagamento_operacional not in ('PAGO','PAGAMENTO_NA_ENTREGA') then
    raise exception 'O pedido ainda não está confirmado para operação.' using errcode = '23514';
  end if;

  if p_acao = 'preparar' then v_novo_status := 'Em Preparo';
  elsif p_acao = 'pronta' then v_novo_status := 'Pronta';
  elsif p_acao = 'rota' then
    if v_entrega.entregador_id is null then
      raise exception 'Atribua um entregador antes de iniciar a rota.' using errcode = '23514';
    end if;
    v_novo_status := 'Saiu para Entrega';
  elsif p_acao = 'tentativa' then
    if v_entrega.status <> 'Saiu para Entrega' then
      raise exception 'Registre a tentativa apenas para uma entrega em rota.' using errcode = '23514';
    end if;
    if v_obs is null or char_length(v_obs) < 3 then
      raise exception 'Informe o motivo da tentativa não concluída.' using errcode = '22023';
    end if;
    v_novo_status := 'Não Entregue';
  elsif p_acao = 'cancelar' then
    if v_entrega.status = 'Saiu para Entrega' then
      raise exception 'Registre a tentativa e retire a entrega da rota antes de cancelar.' using errcode = '23514';
    end if;
    if v_obs is null or char_length(v_obs) < 3 then
      raise exception 'Informe o motivo do cancelamento.' using errcode = '22023';
    end if;
    v_novo_status := 'Cancelado';
  else
    raise exception 'Ação de entrega inválida.' using errcode = '22023';
  end if;

  update public.pedidos
     set status = v_novo_status,
         entrega_observacoes = case when v_obs is null then entrega_observacoes
           else concat_ws(E'\n', nullif(btrim(entrega_observacoes), ''), v_obs) end,
         updated_at = now()
   where id = v_entrega.id;

  -- O CHECK legado aceita status_alterado; a ação específica permanece nos detalhes.
  insert into public.entregas_historico
    (pedido_id, evento, status_anterior, status_novo, entregador_anterior_id,
     entregador_novo_id, ator_id, ator_tipo, detalhes)
  values
    (v_entrega.id, 'status_alterado', v_entrega.status, v_novo_status,
     v_entrega.entregador_id, v_entrega.entregador_id, auth.uid(), 'admin',
     jsonb_build_object('acao_admin', p_acao, 'observacao', v_obs));
  return jsonb_build_object('ok', true, 'status', v_novo_status);
end;
$$;


ALTER FUNCTION public.gerenciar_entrega_admin(p_pedido_id bigint, p_acao text, p_observacao text) OWNER TO postgres;

--
-- Name: gerenciar_plano_marmitas(uuid, text, bigint, date, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.gerenciar_plano_marmitas(p_plano_id uuid, p_acao text, p_entrega_id bigint DEFAULT NULL::bigint, p_data date DEFAULT NULL::date, p_motivo text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare p public.planos_marmitas%rowtype; d public.pedidos%rowtype;
begin
  if not public.is_viva_leve_admin() then raise exception 'Acesso restrito.' using errcode='42501'; end if;
  select * into p from public.planos_marmitas where id=p_plano_id;
  if not found then raise exception 'Plano não encontrado.'; end if;
  if p_acao in ('cancelar','cancelar_entrega','reprogramar') and length(trim(coalesce(p_motivo,'')))<3 then raise exception 'Informe o motivo.'; end if;
  if p_acao='cancelar' then
    update public.planos_marmitas set status='Cancelado' where id=p.id;
    update public.pedidos set status='Cancelado' where plano_id=p.id and status not in ('Entregue','Cancelado');
  elsif p_acao in ('reprogramar','cancelar_entrega','preparar','pronta') then
    select * into d from public.pedidos where id=p_entrega_id and plano_id=p.id for update;
    if not found or d.status in ('Entregue','Cancelado') then raise exception 'Entrega não disponível para alteração.'; end if;
    if p_acao='reprogramar' then
      if d.status='Saiu para Entrega' then raise exception 'Não reprograme uma entrega em rota.'; end if;
      if p_data is null or p_data<(now() at time zone 'America/Sao_Paulo')::date or extract(dow from p_data)=0 then raise exception 'Data inválida; selecione de segunda a sábado.'; end if;
      update public.pedidos set entrega_prevista=p_data where id=d.id;
    elsif p_acao='cancelar_entrega' then
      update public.pedidos set status='Cancelado' where id=d.id;
      update public.planos_marmitas set status='Suspenso' where id=p.id and status<>'Cancelado';
    else
      update public.pedidos set status=case when p_acao='preparar' then 'Em Preparo' else 'Pronta' end where id=d.id;
    end if;
  else raise exception 'Ação inválida.'; end if;
  insert into public.planos_marmitas_historico(plano_id,pedido_entrega_id,evento,detalhes,ator_id)
  values(p.id,p_entrega_id,p_acao,jsonb_build_object('motivo',p_motivo,'data_anterior',d.entrega_prevista,'nova_data',p_data),auth.uid());
end $$;


ALTER FUNCTION public.gerenciar_plano_marmitas(p_plano_id uuid, p_acao text, p_entrega_id bigint, p_data date, p_motivo text) OWNER TO postgres;

--
-- Name: gerenciar_reserva_pagamento_kit(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.gerenciar_reserva_pagamento_kit() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.plano_id is null
     and new.pagamento_status = 'approved'
     and new.pagamento_status is distinct from old.pagamento_status then
    perform public.reservar_estoque_kit_pedido(new.id);
  elsif new.plano_id is null
     and old.pagamento_status = 'approved'
     and new.pagamento_status in ('refunded', 'charged_back', 'cancelled')
     and new.pagamento_status is distinct from old.pagamento_status then
    perform public.liberar_reservas_estoque_kit_pedido(new.id);
  end if;

  if new.plano_id is null
     and new.status = 'Cancelado'
     and new.status is distinct from old.status then
    perform public.liberar_reservas_estoque_kit_pedido(new.id);
  end if;
  return new;
end;
$$;


ALTER FUNCTION public.gerenciar_reserva_pagamento_kit() OWNER TO postgres;

--
-- Name: get_access_options(text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_access_options(lookup_email text) RETURNS text[]
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select coalesce(array_agg(distinct roles.role order by roles.role),array[]::text[]) from public.admin_usuario_roles roles where roles.ativo=true and lower(roles.email)=lower(btrim(lookup_email));
$$;


ALTER FUNCTION public.get_access_options(lookup_email text) OWNER TO postgres;

--
-- Name: get_push_secrets(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_push_secrets() RETURNS TABLE(vapid_public text, vapid_private text, cron_secret text)
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public', 'vault', 'pg_temp'
    AS $$
  select max(decrypted_secret) filter(where name='viva_leve_vapid_public'),
         max(decrypted_secret) filter(where name='viva_leve_vapid_private'),
         max(decrypted_secret) filter(where name='viva_leve_push_cron')
    from vault.decrypted_secrets
   where name in ('viva_leve_vapid_public','viva_leve_vapid_private','viva_leve_push_cron');
$$;


ALTER FUNCTION public.get_push_secrets() OWNER TO postgres;

--
-- Name: has_viva_leve_role(text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.has_viva_leve_role(required_role text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select exists (select 1 from public.admin_usuario_roles roles where roles.ativo=true and roles.role=required_role and lower(roles.email)=lower(coalesce(auth.jwt()->>'email','')));
$$;


ALTER FUNCTION public.has_viva_leve_role(required_role text) OWNER TO postgres;

--
-- Name: iniciar_entrega_pedido(bigint); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.iniciar_entrega_pedido(p_pedido_id bigint) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v_pedido public.pedidos%rowtype;
begin
  if not public.is_viva_leve_delivery() then
    raise exception 'Acesso restrito a entregadores.' using errcode = '42501';
  end if;
  select * into v_pedido from public.pedidos where id = p_pedido_id for update;
  if not found or v_pedido.entregador_id is distinct from auth.uid() then
    raise exception 'Entrega não encontrada ou não atribuída a você.' using errcode = '42501';
  end if;
  if v_pedido.status not in ('Recebido','Em Preparo','Pronta','Não Entregue') then
    raise exception 'A entrega ainda não pode entrar em rota.';
  end if;
  update public.pedidos set status = 'Saiu para Entrega', updated_at = now()
   where id = p_pedido_id and entregador_id = auth.uid();
end;
$$;


ALTER FUNCTION public.iniciar_entrega_pedido(p_pedido_id bigint) OWNER TO postgres;

--
-- Name: is_viva_leve_admin(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.is_viva_leve_admin() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$ select public.has_viva_leve_role('admin'); $$;


ALTER FUNCTION public.is_viva_leve_admin() OWNER TO postgres;

--
-- Name: is_viva_leve_delivery(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.is_viva_leve_delivery() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select public.has_viva_leve_role('delivery');
$$;


ALTER FUNCTION public.is_viva_leve_delivery() OWNER TO postgres;

--
-- Name: is_viva_leve_trainer(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.is_viva_leve_trainer() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$ select public.has_viva_leve_role('trainer'); $$;


ALTER FUNCTION public.is_viva_leve_trainer() OWNER TO postgres;

--
-- Name: liberar_credito_pedido(text, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.liberar_credito_pedido(p_pedido_id text, p_cliente_id uuid DEFAULT NULL::uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_pedido public.pedidos%rowtype;
  v_movimento public.creditos_pagamento_movimentos%rowtype;
begin
  select * into v_pedido from public.pedidos where id::text = p_pedido_id for update;
  if not found then raise exception 'Pedido não encontrado.'; end if;
  if p_cliente_id is not null and v_pedido.cliente_id is distinct from p_cliente_id then
    raise exception 'Pedido não encontrado para este usuário.';
  end if;
  if v_pedido.credito_status <> 'reservado' then return; end if;

  select * into v_movimento
  from public.creditos_pagamento_movimentos
  where pedido_id = v_pedido.id and status = 'reservado'
  for update;
  if not found then return; end if;

  update public.creditos_pagamento
     set valor_reservado = greatest(round(valor_reservado - v_movimento.valor, 2), 0),
         atualizado_em = current_timestamp
   where id = v_movimento.credito_id;
  update public.creditos_pagamento_movimentos
     set status = 'liberado', atualizado_em = now(), expira_em = null
   where id = v_movimento.id;
  update public.pedidos
     set valor_total = coalesce(credito_valor_original, valor_total),
         credito_status = 'liberado',
         credito_pagamento_id = null,
         credito_valor_aplicado = 0,
         credito_valor_original = null,
         updated_at = timezone('utc'::text, now())
   where id = v_pedido.id;
end;
$$;


ALTER FUNCTION public.liberar_credito_pedido(p_pedido_id text, p_cliente_id uuid) OWNER TO postgres;

--
-- Name: liberar_reserva_estoque_kit_entrega(bigint); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.liberar_reserva_estoque_kit_entrega(p_pedido_entrega_id bigint) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_produto record;
begin
  for v_produto in
    select produto_id, sum(quantidade)::integer as quantidade
      from public.estoque_reservas_kit
     where pedido_entrega_id = p_pedido_entrega_id
       and status = 'reservado'
     group by produto_id
     order by produto_id
  loop
    update public.produtos
       set estoque_reservado = estoque_reservado - v_produto.quantidade
     where id = v_produto.produto_id
       and estoque_reservado >= v_produto.quantidade;
    if not found then
      raise exception 'Inconsistência ao liberar a reserva do produto %.', v_produto.produto_id;
    end if;
  end loop;

  update public.estoque_reservas_kit
     set status = 'liberado', atualizado_em = now()
   where pedido_entrega_id = p_pedido_entrega_id
     and status = 'reservado';
end;
$$;


ALTER FUNCTION public.liberar_reserva_estoque_kit_entrega(p_pedido_entrega_id bigint) OWNER TO postgres;

--
-- Name: liberar_reservas_estoque_kit_pedido(bigint); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.liberar_reservas_estoque_kit_pedido(p_pedido_id bigint) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_entrega record;
begin
  for v_entrega in
    select distinct pedido_entrega_id
      from public.estoque_reservas_kit
     where pedido_id = p_pedido_id
       and status = 'reservado'
     order by pedido_entrega_id
  loop
    perform public.liberar_reserva_estoque_kit_entrega(v_entrega.pedido_entrega_id);
  end loop;
end;
$$;


ALTER FUNCTION public.liberar_reservas_estoque_kit_pedido(p_pedido_id bigint) OWNER TO postgres;

--
-- Name: listar_minhas_entregas(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.listar_minhas_entregas() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select coalesce(jsonb_agg(to_jsonb(lista) order by lista.ordem_status, lista.criado_em), '[]'::jsonb)
  from (
    select
      pedidos.id,
      pedidos.status,
      pedidos.endereco_entrega,
      pedidos.endereco,
      case when pedidos.plano_id is null then (select jsonb_agg(i) from jsonb_array_elements(pedidos.itens)i where coalesce(i->>'tipo_produto','avulso')<>'kit') else pedidos.itens end as itens,
      pedidos.criado_em,
      pedidos.updated_at,
      pedidos.entrega_atribuida_em,
      pedidos.saiu_entrega_em,
      pedidos.entregue_em,
      pedidos.entrega_observacoes,
      pedidos.entrega_janela,
      coalesce(raiz.meio_pagamento,pedidos.meio_pagamento) as meio_pagamento,
      coalesce(raiz.pagamento_status,pedidos.pagamento_status) as pagamento_status,
      pedidos.plano_id,pedidos.pedido_origem_id,pedidos.entrega_numero,pedidos.entrega_prevista,
      plano.nome as plano_nome,raiz.valor_total as valor_cobrar,raiz.voucher_bandeira,
      pedidos.tipo_venda,
      coalesce(pedidos.cliente_nome_balcao, clientes.nome_completo, perfis.nome, 'Cliente') as cliente_nome,
      coalesce(pedidos.cliente_telefone_balcao, clientes.telefone, perfis.telefone, '') as cliente_telefone,
      clientes.endereco_complemento,
      null::text as endereco_referencia,
      case
        when pedidos.status = 'Saiu para Entrega' then 1
        when pedidos.status = 'Entregue' then 3
        else 2
      end as ordem_status
    from public.pedidos pedidos
    left join public.pedidos raiz on raiz.id=pedidos.pedido_origem_id
    left join public.planos_marmitas plano on plano.id=pedidos.plano_id
    left join public.perfis_clientes clientes on clientes.id = pedidos.cliente_id
    left join public.perfis perfis on perfis.id = pedidos.cliente_id
    where public.is_viva_leve_delivery()
      and pedidos.entregador_id = auth.uid()
      and not pedidos.somente_planos and pedidos.status<>'Cancelado'
      and (
        pedidos.status <> 'Entregue'
        or coalesce(pedidos.entregue_em, pedidos.updated_at) >= date_trunc('day', now())
      )
  ) lista;
$$;


ALTER FUNCTION public.listar_minhas_entregas() OWNER TO postgres;

--
-- Name: marcar_parcela_financeira_paga(uuid, date, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.marcar_parcela_financeira_paga(p_parcela_id uuid, p_data_pagamento date, p_forma_pagamento text) RETURNS void
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  if not public.is_viva_leve_admin() then
    raise exception 'Acesso restrito a administradores.' using errcode = '42501';
  end if;

  update public.financeiro_parcelas
  set status = 'pago',
      data_pagamento = coalesce(p_data_pagamento, current_date),
      forma_pagamento = coalesce(p_forma_pagamento, forma_pagamento),
      pago_por = auth.uid()
  where id = p_parcela_id and status = 'pendente';

  if not found then
    raise exception 'Parcela pendente não encontrada.' using errcode = 'P0002';
  end if;
end;
$$;


ALTER FUNCTION public.marcar_parcela_financeira_paga(p_parcela_id uuid, p_data_pagamento date, p_forma_pagamento text) OWNER TO postgres;

SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: marketing_ai_usage; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_ai_usage (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    cycle_month date NOT NULL,
    provider text DEFAULT 'OPENAI'::text NOT NULL,
    endpoint text NOT NULL,
    operation text NOT NULL,
    model text NOT NULL,
    status text DEFAULT 'RESERVED'::text NOT NULL,
    idempotency_key text NOT NULL,
    generation_batch_id uuid,
    content_id uuid,
    card_id uuid,
    generation_job_id uuid,
    actor_email text NOT NULL,
    input_tokens bigint DEFAULT 0 NOT NULL,
    cached_input_tokens bigint DEFAULT 0 NOT NULL,
    output_tokens bigint DEFAULT 0 NOT NULL,
    images_generated integer DEFAULT 0 NOT NULL,
    reserved_cost_usd numeric(12,6) NOT NULL,
    estimated_cost_usd numeric(12,6) DEFAULT 0 NOT NULL,
    input_price_per_million_usd numeric(12,6),
    cached_input_price_per_million_usd numeric(12,6),
    output_price_per_million_usd numeric(12,6),
    image_unit_price_usd numeric(12,6),
    provider_request_id text,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    response_snapshot jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    finalized_at timestamp with time zone,
    released_at timestamp with time zone,
    CONSTRAINT marketing_ai_usage_cached_input_tokens_check CHECK ((cached_input_tokens >= 0)),
    CONSTRAINT marketing_ai_usage_estimated_cost_usd_check CHECK ((estimated_cost_usd >= (0)::numeric)),
    CONSTRAINT marketing_ai_usage_images_generated_check CHECK ((images_generated >= 0)),
    CONSTRAINT marketing_ai_usage_input_tokens_check CHECK ((input_tokens >= 0)),
    CONSTRAINT marketing_ai_usage_output_tokens_check CHECK ((output_tokens >= 0)),
    CONSTRAINT marketing_ai_usage_provider_check CHECK ((provider = 'OPENAI'::text)),
    CONSTRAINT marketing_ai_usage_reserved_cost_usd_check CHECK ((reserved_cost_usd >= (0)::numeric)),
    CONSTRAINT marketing_ai_usage_status_check CHECK ((status = ANY (ARRAY['RESERVED'::text, 'FINALIZED'::text, 'RELEASED'::text])))
);


ALTER TABLE public.marketing_ai_usage OWNER TO postgres;

--
-- Name: marketing_ai_finalize_cost(text, bigint, bigint, bigint, integer, numeric, numeric, numeric, numeric, numeric, text, jsonb, jsonb); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.marketing_ai_finalize_cost(p_idempotency_key text, p_input_tokens bigint, p_cached_input_tokens bigint, p_output_tokens bigint, p_images_generated integer, p_estimated_cost_usd numeric, p_input_price numeric, p_cached_input_price numeric, p_output_price numeric, p_image_unit_price numeric, p_provider_request_id text, p_response_snapshot jsonb, p_metadata jsonb) RETURNS public.marketing_ai_usage
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_row public.marketing_ai_usage;
  v_total numeric;
  v_settings public.marketing_ai_budget_settings;
begin
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('marketing-openai-budget:' || date_trunc('month', timezone('UTC', now()))::date::text));
  select * into v_row from public.marketing_ai_usage where idempotency_key=p_idempotency_key for update;
  if not found then raise exception 'OPENAI_COST_RESERVATION_NOT_FOUND'; end if;
  if v_row.status='FINALIZED' then return v_row; end if;
  update public.marketing_ai_usage set
    status='FINALIZED', input_tokens=greatest(coalesce(p_input_tokens,0),0),
    cached_input_tokens=greatest(coalesce(p_cached_input_tokens,0),0),
    output_tokens=greatest(coalesce(p_output_tokens,0),0), images_generated=greatest(coalesce(p_images_generated,0),0),
    estimated_cost_usd=greatest(coalesce(p_estimated_cost_usd,0),0),
    input_price_per_million_usd=p_input_price, cached_input_price_per_million_usd=p_cached_input_price,
    output_price_per_million_usd=p_output_price, image_unit_price_usd=p_image_unit_price,
    provider_request_id=p_provider_request_id, response_snapshot=coalesce(p_response_snapshot,'{}'::jsonb),
    metadata=marketing_ai_usage.metadata || coalesce(p_metadata,'{}'::jsonb), finalized_at=now()
  where id=v_row.id returning * into v_row;

  select coalesce(sum(estimated_cost_usd),0) into v_total from public.marketing_ai_usage
   where cycle_month=v_row.cycle_month and status='FINALIZED';
  select * into v_settings from public.marketing_ai_budget_settings where singleton=true;
  if v_total >= v_settings.alert_75_usd then
    insert into public.marketing_ai_budget_alerts(cycle_month,level,threshold_usd,observed_cost_usd,message)
    values(v_row.cycle_month,'75_PERCENT',v_settings.alert_75_usd,v_total,'Atenção: 75% do orçamento mensal da OpenAI foi atingido.')
    on conflict(cycle_month,level) do nothing;
  end if;
  if v_total >= v_settings.alert_90_usd then
    insert into public.marketing_ai_budget_alerts(cycle_month,level,threshold_usd,observed_cost_usd,message)
    values(v_row.cycle_month,'90_PERCENT',v_settings.alert_90_usd,v_total,'Atenção: 90% do orçamento mensal da OpenAI foi atingido.')
    on conflict(cycle_month,level) do nothing;
  end if;
  if v_total >= v_settings.monthly_limit_usd then
    insert into public.marketing_ai_budget_alerts(cycle_month,level,threshold_usd,observed_cost_usd,message)
    values(v_row.cycle_month,'HARD_LIMIT',v_settings.monthly_limit_usd,v_total,'Limite mensal da OpenAI atingido. Novas gerações pagas foram bloqueadas.')
    on conflict(cycle_month,level) do nothing;
  end if;
  return v_row;
end; $$;


ALTER FUNCTION public.marketing_ai_finalize_cost(p_idempotency_key text, p_input_tokens bigint, p_cached_input_tokens bigint, p_output_tokens bigint, p_images_generated integer, p_estimated_cost_usd numeric, p_input_price numeric, p_cached_input_price numeric, p_output_price numeric, p_image_unit_price numeric, p_provider_request_id text, p_response_snapshot jsonb, p_metadata jsonb) OWNER TO postgres;

--
-- Name: marketing_ai_release_cost(text, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.marketing_ai_release_cost(p_idempotency_key text, p_reason text) RETURNS public.marketing_ai_usage
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_row public.marketing_ai_usage;
begin
  update public.marketing_ai_usage set status='RELEASED', released_at=now(),
    metadata=metadata || jsonb_build_object('release_reason',coalesce(p_reason,'REQUEST_FAILED'))
  where idempotency_key=p_idempotency_key and status='RESERVED' returning * into v_row;
  if not found then select * into v_row from public.marketing_ai_usage where idempotency_key=p_idempotency_key; end if;
  return v_row;
end; $$;


ALTER FUNCTION public.marketing_ai_release_cost(p_idempotency_key text, p_reason text) OWNER TO postgres;

--
-- Name: marketing_ai_reserve_cost(text, text, text, text, numeric, text, uuid, uuid, uuid, uuid, jsonb); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.marketing_ai_reserve_cost(p_idempotency_key text, p_endpoint text, p_operation text, p_model text, p_reserved_cost_usd numeric, p_actor_email text, p_generation_batch_id uuid, p_content_id uuid, p_card_id uuid, p_generation_job_id uuid, p_metadata jsonb) RETURNS public.marketing_ai_usage
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_month date := date_trunc('month', timezone('UTC', now()))::date;
  v_limit numeric;
  v_current numeric;
  v_row public.marketing_ai_usage;
  v_existing boolean := false;
begin
  if p_reserved_cost_usd < 0 then raise exception 'INVALID_OPENAI_COST_RESERVATION'; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('marketing-openai-budget:' || v_month::text));

  select * into v_row from public.marketing_ai_usage where idempotency_key = p_idempotency_key;
  v_existing := found;
  if found and v_row.status in ('RESERVED','FINALIZED') then return v_row; end if;

  select monthly_limit_usd into v_limit from public.marketing_ai_budget_settings where singleton = true;
  select coalesce(sum(case when status='FINALIZED' then estimated_cost_usd else reserved_cost_usd end),0)
    into v_current
    from public.marketing_ai_usage
   where cycle_month=v_month and status in ('RESERVED','FINALIZED');
  if v_current + p_reserved_cost_usd > v_limit then
    raise exception 'OPENAI_MONTHLY_BUDGET_EXCEEDED:%/%', round(v_current,6), round(v_limit,2);
  end if;

  if v_existing then
    update public.marketing_ai_usage set
      status='RESERVED', endpoint=p_endpoint, operation=p_operation, model=p_model,
      reserved_cost_usd=p_reserved_cost_usd, actor_email=p_actor_email,
      generation_batch_id=p_generation_batch_id, content_id=p_content_id, card_id=p_card_id,
      generation_job_id=p_generation_job_id, metadata=coalesce(p_metadata,'{}'::jsonb),
      estimated_cost_usd=0, input_tokens=0, cached_input_tokens=0, output_tokens=0,
      images_generated=0, provider_request_id=null, response_snapshot='{}'::jsonb,
      finalized_at=null, released_at=null
    where id=v_row.id returning * into v_row;
  else
    insert into public.marketing_ai_usage(
      cycle_month,endpoint,operation,model,idempotency_key,reserved_cost_usd,actor_email,
      generation_batch_id,content_id,card_id,generation_job_id,metadata
    ) values (
      v_month,p_endpoint,p_operation,p_model,p_idempotency_key,p_reserved_cost_usd,p_actor_email,
      p_generation_batch_id,p_content_id,p_card_id,p_generation_job_id,coalesce(p_metadata,'{}'::jsonb)
    ) returning * into v_row;
  end if;
  return v_row;
end; $$;


ALTER FUNCTION public.marketing_ai_reserve_cost(p_idempotency_key text, p_endpoint text, p_operation text, p_model text, p_reserved_cost_usd numeric, p_actor_email text, p_generation_batch_id uuid, p_content_id uuid, p_card_id uuid, p_generation_job_id uuid, p_metadata jsonb) OWNER TO postgres;

--
-- Name: marketing_capture_content_history(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.marketing_capture_content_history() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  insert into public.marketing_edit_history(content_id, actor_email, action, previous_state, next_state)
  values (
    new.id,
    coalesce((select auth.jwt()->>'email'), new.updated_by),
    case when old.status is distinct from new.status then 'STATUS_CHANGED' else 'UPDATED' end,
    to_jsonb(old),
    to_jsonb(new)
  );
  return new;
end;
$$;


ALTER FUNCTION public.marketing_capture_content_history() OWNER TO postgres;

--
-- Name: marketing_contents; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_contents (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    title text NOT NULL,
    category text NOT NULL,
    caption text DEFAULT ''::text NOT NULL,
    format public.marketing_content_format DEFAULT 'FEED'::public.marketing_content_format NOT NULL,
    status public.marketing_content_status DEFAULT 'DRAFT'::public.marketing_content_status NOT NULL,
    campaign_id uuid,
    planned_at timestamp with time zone,
    scheduled_at timestamp with time zone,
    published_at timestamp with time zone,
    approved_at timestamp with time zone,
    approved_by text,
    rejected_reason text,
    instagram_media_id text,
    created_by text NOT NULL,
    updated_by text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    last_publish_attempt_at timestamp with time zone,
    last_publish_error text,
    origin text DEFAULT 'MANUAL'::text NOT NULL,
    concept text,
    objective text,
    card_count integer DEFAULT 1 NOT NULL,
    cta text,
    hashtags text[] DEFAULT '{}'::text[] NOT NULL,
    visual_brief text,
    rationale text,
    generation_status text DEFAULT 'NOT_REQUIRED'::text NOT NULL,
    generation_batch_id uuid,
    revision integer DEFAULT 1 NOT NULL,
    risk_level text DEFAULT 'LOW'::text NOT NULL,
    compliance_flags jsonb DEFAULT '[]'::jsonb NOT NULL,
    generation_error text,
    prompt_version text,
    editorial_theme text,
    editorial_insight text,
    editorial_pillar text,
    editorial_hook text,
    visual_concept text,
    visual_prompt text,
    product_asset_keys text[] DEFAULT '{}'::text[] NOT NULL,
    research_refs jsonb DEFAULT '[]'::jsonb NOT NULL,
    editorial_quality jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT marketing_contents_card_count_check CHECK (((card_count >= 1) AND (card_count <= 10))),
    CONSTRAINT marketing_contents_check1 CHECK (((status <> 'PUBLISHED'::public.marketing_content_status) OR ((approved_by IS NOT NULL) AND (approved_at IS NOT NULL) AND (instagram_media_id IS NOT NULL)))),
    CONSTRAINT marketing_contents_generation_status_check CHECK ((generation_status = ANY (ARRAY['NOT_REQUIRED'::text, 'GENERATING'::text, 'READY'::text, 'FAILED'::text]))),
    CONSTRAINT marketing_contents_origin_check CHECK ((origin = ANY (ARRAY['AI'::text, 'MANUAL'::text]))),
    CONSTRAINT marketing_contents_requires_approval CHECK (((status <> ALL (ARRAY['APPROVED'::public.marketing_content_status, 'SCHEDULED'::public.marketing_content_status])) OR ((approved_by IS NOT NULL) AND (approved_at IS NOT NULL)))),
    CONSTRAINT marketing_contents_revision_check CHECK ((revision > 0)),
    CONSTRAINT marketing_contents_risk_level_check CHECK ((risk_level = ANY (ARRAY['LOW'::text, 'MEDIUM'::text, 'HIGH'::text])))
);


ALTER TABLE public.marketing_contents OWNER TO postgres;

--
-- Name: marketing_claim_due_content(integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.marketing_claim_due_content(p_limit integer DEFAULT 4) RETURNS SETOF public.marketing_contents
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  return query
  with claimed as (
    select c.id from public.marketing_contents c
    where c.status='SCHEDULED' and c.planned_at <= now() and c.instagram_media_id is null
      and not exists (select 1 from public.marketing_publish_attempts p where p.content_id=c.id and p.status in ('PROCESSING','REVIEW_REQUIRED'))
    order by c.planned_at for update skip locked limit least(greatest(p_limit,1),10)
  )
  update public.marketing_contents c set status='PUBLISHING',updated_by='[email-removido]',updated_at=now()
  from claimed where c.id=claimed.id returning c.*;
end; $$;


ALTER FUNCTION public.marketing_claim_due_content(p_limit integer) OWNER TO postgres;

--
-- Name: marketing_get_scheduler_secret(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.marketing_get_scheduler_secret() RETURNS text
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'vault'
    AS $$
  select decrypted_secret
  from vault.decrypted_secrets
  where name = 'marketing_scheduler_secret'
  limit 1
$$;


ALTER FUNCTION public.marketing_get_scheduler_secret() OWNER TO postgres;

--
-- Name: marketing_reschedule_content(uuid, timestamp with time zone, integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.marketing_reschedule_content(p_content_id uuid, p_new_planned_at timestamp with time zone, p_expected_revision integer) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_email text := lower((select auth.jwt()) ->> 'email');
  v_content public.marketing_contents%rowtype;
  v_previous timestamptz;
begin
  if v_email is null or not exists (
    select 1 from public.marketing_user_roles r
    where lower(r.email)=v_email and r.active and r.role='admin'
  ) then raise exception 'ADMIN_REQUIRED'; end if;
  if p_new_planned_at is null or p_new_planned_at <= now() + interval '1 minute' then
    raise exception 'FUTURE_SCHEDULE_REQUIRED';
  end if;
  select * into v_content from public.marketing_contents where id=p_content_id for update;
  if not found then raise exception 'CONTENT_NOT_FOUND'; end if;
  if v_content.status not in ('APPROVED','SCHEDULED') then raise exception 'CONTENT_NOT_RESCHEDULABLE'; end if;
  if v_content.instagram_media_id is not null or v_content.published_at is not null then raise exception 'CONTENT_ALREADY_PUBLISHED'; end if;
  if v_content.revision <> p_expected_revision then raise exception 'SCHEDULE_REVISION_CONFLICT'; end if;
  if exists (select 1 from public.marketing_publish_attempts p where p.content_id=p_content_id) then
    raise exception 'PUBLICATION_ALREADY_CLAIMED';
  end if;
  v_previous := v_content.planned_at;
  update public.marketing_contents
    set planned_at=p_new_planned_at, scheduled_at=p_new_planned_at,
        status='SCHEDULED', updated_by=v_email, revision=revision+1
    where id=p_content_id;
  insert into public.marketing_audit_logs
    (actor_email,actor_type,action,entity_type,entity_id,previous_state,next_state)
    values (v_email,'user','CONTENT_RESCHEDULED','marketing_content',p_content_id::text,
      jsonb_build_object('planned_at',v_previous,'revision',p_expected_revision),
      jsonb_build_object('planned_at',p_new_planned_at,'revision',p_expected_revision+1,'scheduler','viva-leve-publish-due-content'));
  return jsonb_build_object('id',p_content_id,'status','SCHEDULED','planned_at',p_new_planned_at,
    'previous_planned_at',v_previous,'revision',p_expected_revision+1);
end; $$;


ALTER FUNCTION public.marketing_reschedule_content(p_content_id uuid, p_new_planned_at timestamp with time zone, p_expected_revision integer) OWNER TO postgres;

--
-- Name: marketing_validate_content_transition(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.marketing_validate_content_transition() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  allowed boolean := false;
  ready_assets integer;
  ready_cards integer;
begin
  if old.status = new.status then
    new.updated_at = now();
    return new;
  end if;
  allowed := case old.status
    when 'DRAFT' then new.status in ('PENDING_APPROVAL','REJECTED')
    when 'PENDING_APPROVAL' then new.status in ('DRAFT','SCHEDULED','REJECTED')
    when 'APPROVED' then new.status in ('SCHEDULED','PUBLISHING','PUBLISHED','ERROR','REJECTED')
    when 'SCHEDULED' then new.status in ('PUBLISHING','REJECTED')
    when 'PUBLISHING' then new.status in ('PUBLISHED','ERROR')
    when 'ERROR' then new.status in ('DRAFT','SCHEDULED','REJECTED')
    else false
  end;
  if not allowed then raise exception 'INVALID_MARKETING_CONTENT_TRANSITION:%->%', old.status, new.status; end if;
  if new.status in ('SCHEDULED','PUBLISHING','PUBLISHED') then
    if new.approved_by is null or new.approved_at is null then raise exception 'HUMAN_APPROVAL_REQUIRED'; end if;
    if nullif(btrim(new.caption),'') is null then raise exception 'CAPTION_REQUIRED'; end if;
    if new.planned_at is null then raise exception 'PLANNED_AT_REQUIRED'; end if;
    select count(*) into ready_assets from public.marketing_assets a
      where a.content_id=new.id and a.is_active and a.mime_type in ('image/jpeg','image/png','video/mp4');
    if (new.format='CAROUSEL' and (ready_assets < 3 or ready_assets > 10 or new.card_count <> ready_assets)) or
       (new.format<>'CAROUSEL' and ready_assets <> 1) then raise exception 'READY_ASSET_COUNT_INVALID'; end if;
    if new.origin='AI' then
      select count(*) into ready_cards from public.marketing_content_cards c
        where c.content_id=new.id and c.status='READY' and c.asset_id is not null;
      if ready_cards <> new.card_count or ready_assets <> new.card_count then raise exception 'AI_CARDS_NOT_READY'; end if;
    end if;
  end if;
  new.updated_at = now();
  return new;
end; $$;


ALTER FUNCTION public.marketing_validate_content_transition() OWNER TO postgres;

--
-- Name: normalizar_credito_pagamento(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.normalizar_credito_pagamento() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  new.chave := upper(btrim(new.chave));
  new.email_restricao := nullif(lower(btrim(new.email_restricao)), '');
  new.valor_origem := round(new.valor_origem, 2);
  if tg_op = 'INSERT' then
    new.valor_disponivel := new.valor_origem;
    new.valor_reservado := 0;
  end if;
  new.atualizado_em := current_timestamp;
  return new;
end;
$$;


ALTER FUNCTION public.normalizar_credito_pagamento() OWNER TO postgres;

--
-- Name: normalizar_financeiro_pedido_online(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.normalizar_financeiro_pedido_online() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_loja jsonb := '{}'::jsonb;
  v_desconto numeric := 0;
  v_cupom numeric;
begin
  if coalesce(new.tipo_venda, 'online') <> 'online'
     or new.plano_id is not null
     or new.pedido_origem_id is not null then
    return new;
  end if;

  select coalesce(valor, '{}'::jsonb)
    into v_loja
    from public.app_config
   where chave = 'loja_config';

  if new.checkout_idempotencia is null then
    new.valor_frete := greatest(0, coalesce((v_loja->>'taxa_entrega_padrao')::numeric, 10));
  end if;

  if coalesce((v_loja->>'cupom_dia_d_ativo')::boolean, false) then
    v_desconto := greatest(v_desconto, coalesce((v_loja->>'cupom_dia_d_percentual')::numeric, 0));
  end if;

  if new.cupom_id is not null then
    select percentual_desconto
      into v_cupom
      from public.cupons_desconto
     where id = new.cupom_id
       and cliente_id = new.cliente_id
       and status = 'aberto'
       and data_validade >= now();
    if not found then
      raise exception 'Cupom inválido ou expirado.' using errcode = '23514';
    end if;
    v_desconto := greatest(v_desconto, v_cupom);
  end if;

  v_desconto := least(100, greatest(0, v_desconto));
  new.desconto_percentual := v_desconto;
  new.desconto_valor := round(greatest(0, coalesce(new.subtotal_produtos, 0)) * v_desconto / 100, 2);
  new.valor_total := round(greatest(0, coalesce(new.subtotal_produtos, 0) - new.desconto_valor + coalesce(new.valor_frete, 0)), 2);
  new.total := new.valor_total;
  return new;
end;
$$;


ALTER FUNCTION public.normalizar_financeiro_pedido_online() OWNER TO postgres;

--
-- Name: normalizar_regiao_atendimento(text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.normalizar_regiao_atendimento(valor text) RETURNS text
    LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
    SET search_path TO 'pg_catalog'
    AS $$
  SELECT regexp_replace(
    translate(
      lower(btrim(valor)),
      'áàâãäéèêëíìîïóòôõöúùûüç',
      'aaaaaeeeeiiiiooooouuuuc'
    ),
    '[[:space:]]+',
    ' ',
    'g'
  )
$$;


ALTER FUNCTION public.normalizar_regiao_atendimento(valor text) OWNER TO postgres;

--
-- Name: normalizar_voucher_operacional(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.normalizar_voucher_operacional() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_meio_raiz text;
begin
  if new.plano_id is null
     and new.checkout_idempotencia is not null
     and new.meio_pagamento = 'voucher_presencial' then
    new.status := 'Em Preparo';
    new.pagamento_status := coalesce(new.pagamento_status, 'pending');
  elsif new.plano_id is not null and new.pedido_origem_id is not null then
    select meio_pagamento into v_meio_raiz from public.pedidos where id = new.pedido_origem_id;
    if v_meio_raiz = 'voucher_presencial' and new.entrega_numero = 1 then
      new.status := 'Em Preparo';
    end if;
  end if;
  return new;
end;
$$;


ALTER FUNCTION public.normalizar_voucher_operacional() OWNER TO postgres;

--
-- Name: obter_codigo_entrega_cliente(bigint); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.obter_codigo_entrega_cliente(p_pedido_id bigint) RETURNS text
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'private', 'pg_temp'
    AS $$
declare
  v_pedido public.pedidos%rowtype;
begin
  select * into v_pedido from public.pedidos where id = p_pedido_id;
  if not found or v_pedido.cliente_id is distinct from auth.uid() then
    raise exception 'Pedido não encontrado.' using errcode = '42501';
  end if;
  if v_pedido.status <> 'Saiu para Entrega'
     or v_pedido.entrega_codigo_salt is null
     or v_pedido.entrega_codigo_utilizado_em is not null then
    return null;
  end if;
  return private.codigo_entrega(v_pedido.id, v_pedido.entrega_codigo_salt);
end;
$$;


ALTER FUNCTION public.obter_codigo_entrega_cliente(p_pedido_id bigint) OWNER TO postgres;

--
-- Name: plano_nutri_ai_claim(uuid, uuid, text, text, numeric); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.plano_nutri_ai_claim(p_requisicao_id uuid, p_user_id uuid, p_idempotency_key text, p_model text, p_reserved_cost_usd numeric DEFAULT 0.03) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_week_start date := (
    timezone('America/Sao_Paulo', now())::date
    - (extract(isodow from timezone('America/Sao_Paulo', now()))::integer - 1)
  );
  v_existing public.plano_nutri_ai_usage%rowtype;
  v_committed numeric := 0;
  v_id uuid;
begin
  if p_requisicao_id is null or p_user_id is null or coalesce(trim(p_idempotency_key), '') = '' then
    raise exception 'INVALID_AI_CLAIM';
  end if;
  if p_reserved_cost_usd <= 0 or p_reserved_cost_usd > 1 then
    raise exception 'INVALID_AI_RESERVATION';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('plano_nutri_ai:' || v_week_start::text, 0));

  update public.plano_nutri_ai_usage
  set status = 'FALLBACK', generation_source = 'FALLBACK', result = 'STALE_RESERVATION_RELEASED',
      fallback_reason = 'OPENAI_TIMEOUT', reserved_cost_usd = 0, finalized_at = now(), updated_at = now()
  where idempotency_key = p_idempotency_key
    and status = 'RESERVED'
    and created_at < now() - interval '5 minutes';

  select * into v_existing
  from public.plano_nutri_ai_usage
  where idempotency_key = p_idempotency_key;

  if found then
    return jsonb_build_object(
      'allowed', false,
      'replayed', true,
      'log_id', v_existing.id,
      'status', v_existing.status,
      'source', v_existing.generation_source,
      'reason', coalesce(v_existing.fallback_reason,
        case when v_existing.status = 'RESERVED' then 'AI_GENERATION_IN_PROGRESS' end),
      'response', v_existing.response_snapshot,
      'input_tokens', v_existing.input_tokens,
      'cached_input_tokens', v_existing.cached_input_tokens,
      'output_tokens', v_existing.output_tokens,
      'cost_usd', v_existing.estimated_cost_usd,
      'provider_request_id', v_existing.provider_request_id,
      'week_start', v_existing.week_start
    );
  end if;

  select coalesce(sum(
    case when status = 'RESERVED' then reserved_cost_usd else estimated_cost_usd end
  ), 0)
  into v_committed
  from public.plano_nutri_ai_usage
  where week_start = v_week_start
    and status in ('RESERVED', 'AI_SUCCESS', 'FALLBACK');

  if v_committed >= 1 or v_committed + p_reserved_cost_usd > 1 then
    insert into public.plano_nutri_ai_usage (
      requisicao_id, user_id, idempotency_key, week_start, model,
      status, generation_source, result, fallback_reason
    ) values (
      p_requisicao_id, p_user_id, p_idempotency_key, v_week_start, p_model,
      'FALLBACK', 'FALLBACK', 'BUDGET_REJECTED', 'WEEKLY_AI_BUDGET_REACHED'
    ) returning id into v_id;

    return jsonb_build_object(
      'allowed', false,
      'replayed', false,
      'log_id', v_id,
      'status', 'FALLBACK',
      'source', 'FALLBACK',
      'reason', 'WEEKLY_AI_BUDGET_REACHED',
      'week_start', v_week_start,
      'week_committed_usd', v_committed
    );
  end if;

  insert into public.plano_nutri_ai_usage (
    requisicao_id, user_id, idempotency_key, week_start, model,
    status, generation_source, result, reserved_cost_usd
  ) values (
    p_requisicao_id, p_user_id, p_idempotency_key, v_week_start, p_model,
    'RESERVED', 'AI', 'IN_PROGRESS', p_reserved_cost_usd
  ) returning id into v_id;

  return jsonb_build_object(
    'allowed', true,
    'replayed', false,
    'log_id', v_id,
    'status', 'RESERVED',
    'source', 'AI',
    'week_start', v_week_start,
    'week_committed_usd', v_committed,
    'reserved_cost_usd', p_reserved_cost_usd
  );
end;
$$;


ALTER FUNCTION public.plano_nutri_ai_claim(p_requisicao_id uuid, p_user_id uuid, p_idempotency_key text, p_model text, p_reserved_cost_usd numeric) OWNER TO postgres;

--
-- Name: plano_nutri_ai_finalize(uuid, text, text, text, bigint, bigint, bigint, numeric, text, jsonb); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.plano_nutri_ai_finalize(p_log_id uuid, p_status text, p_result text, p_fallback_reason text, p_input_tokens bigint, p_cached_input_tokens bigint, p_output_tokens bigint, p_estimated_cost_usd numeric, p_provider_request_id text, p_response_snapshot jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_row public.plano_nutri_ai_usage%rowtype;
begin
  if p_status not in ('AI_SUCCESS', 'FALLBACK') then
    raise exception 'INVALID_AI_FINAL_STATUS';
  end if;

  update public.plano_nutri_ai_usage
  set status = p_status,
      generation_source = case when p_status = 'AI_SUCCESS' then 'AI' else 'FALLBACK' end,
      result = coalesce(nullif(trim(p_result), ''), p_status),
      fallback_reason = p_fallback_reason,
      input_tokens = greatest(coalesce(p_input_tokens, 0), 0),
      cached_input_tokens = greatest(coalesce(p_cached_input_tokens, 0), 0),
      output_tokens = greatest(coalesce(p_output_tokens, 0), 0),
      estimated_cost_usd = greatest(coalesce(p_estimated_cost_usd, 0), 0),
      provider_request_id = p_provider_request_id,
      response_snapshot = p_response_snapshot,
      reserved_cost_usd = 0,
      finalized_at = now(),
      updated_at = now()
  where id = p_log_id
  returning * into v_row;

  if not found then raise exception 'AI_USAGE_NOT_FOUND'; end if;
  return jsonb_build_object('ok', true, 'log_id', v_row.id, 'status', v_row.status);
end;
$$;


ALTER FUNCTION public.plano_nutri_ai_finalize(p_log_id uuid, p_status text, p_result text, p_fallback_reason text, p_input_tokens bigint, p_cached_input_tokens bigint, p_output_tokens bigint, p_estimated_cost_usd numeric, p_provider_request_id text, p_response_snapshot jsonb) OWNER TO postgres;

--
-- Name: pode_ver_historico_entrega(bigint); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.pode_ver_historico_entrega(p_pedido_id bigint) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select public.is_viva_leve_admin() or exists (
    select 1 from public.pedidos pedidos
    where pedidos.id = p_pedido_id
      and (pedidos.cliente_id = auth.uid() or pedidos.entregador_id = auth.uid())
  );
$$;


ALTER FUNCTION public.pode_ver_historico_entrega(p_pedido_id bigint) OWNER TO postgres;

--
-- Name: premium_activate_pending(uuid, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.premium_activate_pending(p_user_id uuid, p_email text) RETURNS integer
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare r record; n integer:=0; gid uuid;
begin
  if not premium_private.verified_user(p_user_id) or premium_private.user_by_email(p_email) is distinct from p_user_id then raise exception 'Verified email mismatch'; end if;
  perform pg_advisory_xact_lock(hashtextextended('premium-pending:'||lower(trim(p_email)),0));
  for r in select pb.* from public.premium_pending_benefits pb where pb.normalized_email=lower(trim(p_email)) and pb.status='PENDING_REGISTRATION'
    and (pb.expires_at is null or pb.expires_at>now()) order by pb.created_at for update loop
    gid:=public.premium_grant_access(p_user_id,r.plan_id,r.duration_days,
      case when (select partner_type from public.premium_partners where id=r.partner_id)='CANAL PRÓPRIO' then 'VIP_GROUP' else 'PARTNER' end,
      r.partner_id::text,'pending:'||r.id::text,null,'Ativação automática de benefício pendente',r.partner_id);
    update public.premium_pending_benefits set status='ACTIVATED',user_id=p_user_id,grant_id=gid,activated_at=now() where id=r.id;
    update public.premium_import_rows set status='ACTIVATED',user_id=p_user_id,grant_id=gid where id=r.import_row_id;
    n:=n+1;
  end loop;
  return n;
end $$;


ALTER FUNCTION public.premium_activate_pending(p_user_id uuid, p_email text) OWNER TO postgres;

--
-- Name: premium_admin_save_plan(uuid, jsonb); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.premium_admin_save_plan(p_actor_id uuid, p_data jsonb) RETURNS uuid
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare v_id uuid; v_resources text[];
begin
  if not premium_private.is_admin(p_actor_id) then
    raise exception 'Administrator required';
  end if;
  perform set_config('premium.actor_id',p_actor_id::text,true);
  perform set_config('premium.agent','admin_api',true);
  select array_agg(distinct value order by value) into v_resources from jsonb_array_elements_text(p_data->'resources');
  if v_resources is null or not v_resources <@ array['diet.generate','diet.advanced','training.access'] then
    raise exception 'Unsupported resources';
  end if;
  if p_data->>'id' is null then
    insert into public.premium_plans(code,name,description,price_cents,duration_days,resources,active,highlighted,display_order,promotional_text,renewable)
    values(p_data->>'code',p_data->>'name',p_data->>'description',(p_data->>'price_cents')::integer,
      (p_data->>'duration_days')::integer,v_resources,(p_data->>'active')::boolean,(p_data->>'highlighted')::boolean,
      (p_data->>'display_order')::integer,p_data->>'promotional_text',(p_data->>'renewable')::boolean) returning id into v_id;
  else
    update public.premium_plans set name=p_data->>'name',description=p_data->>'description',
      price_cents=(p_data->>'price_cents')::integer,duration_days=(p_data->>'duration_days')::integer,resources=v_resources,
      active=(p_data->>'active')::boolean,highlighted=(p_data->>'highlighted')::boolean,
      display_order=(p_data->>'display_order')::integer,promotional_text=p_data->>'promotional_text',renewable=(p_data->>'renewable')::boolean
    where id=(p_data->>'id')::uuid and version=(p_data->>'version')::integer returning id into v_id;
    if v_id is null then raise exception 'Configuration changed; reload before saving'; end if;
  end if;
  return v_id;
end $$;


ALTER FUNCTION public.premium_admin_save_plan(p_actor_id uuid, p_data jsonb) OWNER TO postgres;

--
-- Name: premium_grant_access(uuid, uuid, integer, text, text, text, uuid, text, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.premium_grant_access(p_user_id uuid, p_plan_id uuid, p_duration_days integer, p_source_type text, p_source_id text, p_idempotency_key text, p_actor_id uuid, p_reason text, p_partner_id uuid DEFAULT NULL::uuid) RETURNS uuid
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_plan public.premium_plans%rowtype;
  v_existing public.premium_grants%rowtype;
  v_grant_id uuid := gen_random_uuid();
  v_now timestamptz := now();
  v_resource text;
  v_end timestamptz;
  v_start timestamptz;
  v_max_end timestamptz := now();
  v_policy text;
begin
  if p_user_id is null or p_plan_id is null or p_duration_days is null
    or p_duration_days not between 1 and 3660
    or p_source_type is null or p_source_type not in ('SUBSCRIPTION','PURCHASE_REWARD','PARTNER','VIP_GROUP','ADMIN','PROMOTION')
    or coalesce(length(trim(p_reason)),0) not between 1 and 1000
    or coalesce(length(trim(p_idempotency_key)),0) not between 1 and 250
    or coalesce(length(trim(p_source_id)),0) not between 1 and 200 then
    raise exception 'Invalid grant parameters';
  end if;
  -- Serialize grants per account, not all customers or any store order.
  perform pg_advisory_xact_lock(hashtextextended('premium:' || p_user_id::text,0));
  select * into v_existing from public.premium_grants g where g.idempotency_key = p_idempotency_key;
  if found then
    if v_existing.user_id <> p_user_id or v_existing.plan_id <> p_plan_id
      or v_existing.source_type <> p_source_type or v_existing.source_id <> p_source_id
      or v_existing.duration_days <> p_duration_days or v_existing.partner_id is distinct from p_partner_id then
      raise exception 'Idempotency key conflict';
    end if;
    return v_existing.id;
  end if;
  select * into strict v_plan from public.premium_plans where id=p_plan_id;
  if not v_plan.active then raise exception 'Inactive plan'; end if;
  if not premium_private.verified_user(p_user_id) then
    raise exception 'Verified account required';
  end if;
  if p_source_type in ('PARTNER','VIP_GROUP') then
    if not exists(select 1 from public.premium_partners partner where partner.id=p_partner_id
      and partner.active and partner.start_at <= v_now and (partner.end_at is null or partner.end_at > v_now)
      and partner.plan_id=p_plan_id and partner.duration_days=p_duration_days
      and p_source_id=partner.id::text) then raise exception 'Invalid partner benefit'; end if;
  elsif p_partner_id is not null then raise exception 'Unexpected partner';
  end if;
  select accumulation_policy into strict v_policy from public.premium_settings where id;
  insert into public.premium_grants(id,user_id,plan_id,plan_snapshot,duration_days,source_type,source_id,
    idempotency_key,partner_id,start_at,expires_at,actor_id,reason)
  values(v_grant_id,p_user_id,p_plan_id,to_jsonb(v_plan),p_duration_days,p_source_type,p_source_id,
    p_idempotency_key,p_partner_id,v_now,v_now+make_interval(days=>p_duration_days),p_actor_id,p_reason);
  for v_resource in select distinct unnest(v_plan.resources) loop
    select greatest(v_now,coalesce(max(period.expires_at),v_now)) into v_start
    from public.premium_resource_periods period join public.premium_grants g on g.id=period.grant_id
    where period.user_id=p_user_id and period.resource=v_resource and g.status in ('ACTIVE','REVIEW_REQUIRED');
    -- Paid renewals always extend. KEEP_ACTIVE applies only to non-paid benefits.
    if v_policy='KEEP_ACTIVE' and p_source_type <> 'SUBSCRIPTION' and v_start > v_now then
      v_end := v_start;
    else
      v_end := v_start + make_interval(days=>p_duration_days);
      insert into public.premium_resource_periods(grant_id,user_id,resource,start_at,expires_at)
      values(v_grant_id,p_user_id,v_resource,v_start,v_end);
    end if;
    v_max_end := greatest(v_max_end,v_end);
  end loop;
  update public.premium_grants set expires_at=v_max_end where id=v_grant_id;
  insert into public.premium_audit(actor_id,action,entity,entity_id,after_state,origin)
  select p_actor_id,'GRANT','premium_grants',g.id::text,to_jsonb(g),p_source_type from public.premium_grants g where id=v_grant_id;
  return v_grant_id;
end $$;


ALTER FUNCTION public.premium_grant_access(p_user_id uuid, p_plan_id uuid, p_duration_days integer, p_source_type text, p_source_id text, p_idempotency_key text, p_actor_id uuid, p_reason text, p_partner_id uuid) OWNER TO postgres;

--
-- Name: premium_has_access(text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.premium_has_access(p_resource text) RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select exists(select 1 from public.premium_resource_periods period
    join public.premium_grants g on g.id=period.grant_id
    where period.user_id=(select auth.uid()) and period.resource=p_resource
      and period.start_at<=now() and period.expires_at>now() and g.status in ('ACTIVE','REVIEW_REQUIRED'));
$$;


ALTER FUNCTION public.premium_has_access(p_resource text) OWNER TO postgres;

--
-- Name: premium_record_change(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.premium_record_change() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if TG_OP = 'UPDATE' then
    NEW.version := OLD.version + 1;
    NEW.updated_at := now();
  end if;
  insert into public.premium_audit(actor_id,agent,action,entity,entity_id,before_state,after_state,origin)
  values (nullif(current_setting('premium.actor_id',true),'')::uuid,
    coalesce(nullif(current_setting('premium.agent',true),''),'database'),TG_OP,TG_TABLE_NAME,
    NEW.id::text,case when TG_OP='UPDATE' then to_jsonb(OLD) else null end,to_jsonb(NEW),'configuration');
  return NEW;
end $$;


ALTER FUNCTION public.premium_record_change() OWNER TO postgres;

--
-- Name: premium_record_payment(uuid, text, text, integer, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.premium_record_payment(p_checkout_id uuid, p_payment_id text, p_status text, p_amount_cents integer, p_detail text) RETURNS uuid
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare c public.premium_checkouts%rowtype; gid uuid; normalized text;
begin
  select * into strict c from public.premium_checkouts where id=p_checkout_id for update;
  normalized:=case when lower(p_status) in ('approved','paid','confirmed') then 'APPROVED'
    when lower(p_status) in ('pending') then 'PENDING' when lower(p_status) in ('in_process','processing') then 'PROCESSING'
    when lower(p_status) in ('rejected','declined','failed') then 'DECLINED' when lower(p_status)='cancelled' then 'CANCELLED'
    when lower(p_status)='refunded' then 'REFUNDED' when lower(p_status)='charged_back' then 'CHARGEBACK' else 'ERROR' end;
  if normalized='APPROVED' and p_amount_cents is distinct from c.amount_cents then raise exception 'Payment amount mismatch'; end if;
  update public.premium_checkouts set gateway_payment_id=coalesce(gateway_payment_id,p_payment_id),status=normalized,status_detail=p_detail,
    paid_at=case when normalized='APPROVED' then coalesce(paid_at,now()) else paid_at end,updated_at=now() where id=c.id;
  insert into public.premium_payment_events(checkout_id,gateway,gateway_event_id,status,amount_cents,processed_at)
  values(c.id,c.gateway,p_payment_id,normalized,p_amount_cents,now()) on conflict do nothing;
  if normalized='APPROVED' then
    gid:=public.premium_grant_access(c.user_id,c.plan_id,c.duration_days,'SUBSCRIPTION',p_payment_id,'subscription:'||p_payment_id,null,'Pagamento confirmado pelo gateway',null);
  elsif normalized in ('REFUNDED','CHARGEBACK') then
    update public.premium_grants set status='REVIEW_REQUIRED' where source_type='SUBSCRIPTION' and source_id=p_payment_id and status='ACTIVE';
    insert into public.premium_audit(action,entity,entity_id,after_state,origin) values('PAYMENT_REVIEW','premium_checkouts',c.id::text,jsonb_build_object('status',normalized),c.gateway);
  end if;
  return gid;
end $$;


ALTER FUNCTION public.premium_record_payment(p_checkout_id uuid, p_payment_id text, p_status text, p_amount_cents integer, p_detail text) OWNER TO postgres;

--
-- Name: preparar_codigo_status_entrega(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.preparar_codigo_status_entrega() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'private', 'pg_temp'
    AS $$
declare
  v_codigo text;
begin
  if new.status = 'Saiu para Entrega' and old.status is distinct from 'Saiu para Entrega' then
    if new.entregador_id is null then
      raise exception 'Atribua um entregador antes de iniciar a entrega.' using errcode = '23514';
    end if;
    new.entrega_codigo_salt := gen_random_uuid();
    v_codigo := private.codigo_entrega(new.id, new.entrega_codigo_salt);
    new.entrega_codigo_hash := private.hash_codigo_entrega(v_codigo, new.entrega_codigo_salt);
    new.entrega_codigo_gerado_em := now();
    new.entrega_codigo_utilizado_em := null;
    new.entrega_tentativas_codigo := 0;
    new.entrega_bloqueado_ate := null;
    new.saiu_entrega_em := coalesce(new.saiu_entrega_em, now());
  elsif new.status = 'Entregue' and old.status is distinct from 'Entregue' then
    new.entregue_em := coalesce(new.entregue_em, now());
    new.entrega_codigo_utilizado_em := coalesce(new.entrega_codigo_utilizado_em, now());
    new.entrega_codigo_hash := null;
    new.entrega_codigo_salt := null;
    new.entrega_bloqueado_ate := null;
  elsif old.status = 'Saiu para Entrega' and new.status not in ('Saiu para Entrega', 'Entregue') then
    new.entrega_codigo_hash := null;
    new.entrega_codigo_salt := null;
    new.entrega_codigo_utilizado_em := now();
    new.entrega_bloqueado_ate := null;
  end if;
  return new;
end;
$$;


ALTER FUNCTION public.preparar_codigo_status_entrega() OWNER TO postgres;

--
-- Name: preparar_pagamento_plano(bigint, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.preparar_pagamento_plano(p_pedido_id bigint, p_meio text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_pedido public.pedidos%rowtype;
  v_meio text;
  v_produto record;
begin
  select * into v_pedido
    from public.pedidos
   where id = p_pedido_id
   for update;
  if not found or v_pedido.plano_id is not null then
    raise exception 'Pague o pedido principal.';
  end if;
  if v_pedido.checkout_idempotencia is null then return; end if;

  v_meio := case when p_meio like 'cielo_%' then 'cielo' else p_meio end;
  if v_meio not in ('pix', 'mercado_pago', 'cielo') or v_meio is null then
    raise exception 'Meio inválido.';
  end if;
  if v_pedido.pagamento_status = 'approved'
     or v_pedido.status = 'Cancelado'
     or exists (
       select 1 from public.planos_marmitas
        where pedido_id = v_pedido.id and status = 'Cancelado'
     ) then
    raise exception 'Plano pago ou cancelado.';
  end if;
  if not coalesce((
    select (valor->'meios_pagamento'->>v_meio)::boolean
      from public.app_config where chave = 'loja_config'
  ), true) then
    raise exception 'Meio desativado.';
  end if;

  for v_produto in
    select (item->>'id')::bigint as produto_id,
           min(produto.nome) as nome,
           sum((item->>'quantidade')::integer)::integer as quantidade,
           min(produto.estoque_disponivel)::integer as disponivel
      from public.pedidos entrega
      cross join lateral jsonb_array_elements(entrega.itens) item
      join public.produtos produto on produto.id = (item->>'id')::bigint
     where entrega.pedido_origem_id = v_pedido.id
       and entrega.plano_id is not null
       and entrega.status <> 'Cancelado'
       and not entrega.plano_estoque_baixado
     group by (item->>'id')::bigint
     order by (item->>'id')::bigint
  loop
    if v_produto.disponivel < v_produto.quantidade then
      raise exception 'Estoque insuficiente para % no kit. Disponível: %.',
        v_produto.nome, v_produto.disponivel;
    end if;
  end loop;

  update public.pedidos set meio_pagamento = p_meio where id = v_pedido.id;
end;
$$;


ALTER FUNCTION public.preparar_pagamento_plano(p_pedido_id bigint, p_meio text) OWNER TO postgres;

--
-- Name: processar_pagamento_pedido_cielo(text, text, text, integer, text, text, text, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.processar_pagamento_pedido_cielo(p_pedido_id text, p_payment_id text, p_tid text, p_cielo_status integer, p_return_code text, p_return_message text, p_pagamento_status text, p_status_pedido text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_pedido public.pedidos%rowtype;
  v_item jsonb;
  v_produto_id integer;
  v_quantidade integer;
begin
  select *
    into v_pedido
    from public.pedidos
   where id::text = p_pedido_id
   for update;

  if not found then
    raise exception 'Pedido % nao encontrado.', p_pedido_id;
  end if;

  if v_pedido.plano_id is not null then raise exception 'Pague apenas o pedido principal do plano.'; end if;


  if v_pedido.pagamento_status = 'approved' then
    update public.pedidos
       set cielo_payment_id = coalesce(p_payment_id, cielo_payment_id),
           cielo_tid = coalesce(p_tid, cielo_tid),
           updated_at = timezone('utc'::text, now())
     where id::text = p_pedido_id;
    return;
  end if;

  if p_pagamento_status = 'approved' then
    for v_item in
      select value
        from jsonb_array_elements(coalesce(v_pedido.itens::jsonb, '[]'::jsonb))
    loop
      v_produto_id := nullif(v_item ->> 'id', '')::integer;
      v_quantidade := greatest(coalesce(nullif(v_item ->> 'quantidade', '')::integer, 0), 0);

      if v_produto_id is not null and v_quantidade > 0 and exists(select 1 from public.produtos where id=v_produto_id and tipo_produto<>'kit') then
        update public.produtos
           set estoque = estoque - v_quantidade
         where id = v_produto_id
           and estoque >= v_quantidade;

        if not found then
          raise exception 'Estoque insuficiente para o produto %.', v_produto_id;
        end if;
      end if;
    end loop;
  end if;

  update public.pedidos
     set status = p_status_pedido,
         meio_pagamento = 'cielo_alelo',
         cielo_payment_id = p_payment_id,
         cielo_tid = p_tid,
         cielo_status = p_cielo_status,
         cielo_return_code = p_return_code,
         cielo_return_message = p_return_message,
         pagamento_status = p_pagamento_status,
         updated_at = timezone('utc'::text, now())
   where id::text = p_pedido_id;
end;
$$;


ALTER FUNCTION public.processar_pagamento_pedido_cielo(p_pedido_id text, p_payment_id text, p_tid text, p_cielo_status integer, p_return_code text, p_return_message text, p_pagamento_status text, p_status_pedido text) OWNER TO postgres;

--
-- Name: processar_pagamento_pedido_mp(text, text, text, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.processar_pagamento_pedido_mp(p_pedido_id text, p_payment_id text, p_pagamento_status text, p_status_pedido text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
  v_pedido public.pedidos%ROWTYPE;
  v_item jsonb;
  v_produto_id integer;
  v_quantidade integer;
BEGIN
  SELECT *
    INTO v_pedido
    FROM public.pedidos
   WHERE id::text = p_pedido_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pedido % nao encontrado.', p_pedido_id;
  END IF;

  if v_pedido.plano_id is not null then raise exception 'Pague apenas o pedido principal do plano.'; end if;


  IF v_pedido.pagamento_status = 'approved' THEN
    UPDATE public.pedidos
       SET mercado_pago_payment_id = COALESCE(p_payment_id, mercado_pago_payment_id),
           updated_at = timezone('utc'::text, now())
     WHERE id::text = p_pedido_id;
    RETURN;
  END IF;

  IF p_pagamento_status = 'approved' THEN
    FOR v_item IN
      SELECT value
        FROM jsonb_array_elements(COALESCE(v_pedido.itens::jsonb, '[]'::jsonb))
    LOOP
      v_produto_id := NULLIF(v_item ->> 'id', '')::integer;
      v_quantidade := GREATEST(COALESCE(NULLIF(v_item ->> 'quantidade', '')::integer, 0), 0);

      if v_produto_id is not null and v_quantidade > 0 and exists(select 1 from public.produtos where id=v_produto_id and tipo_produto<>'kit') then
        UPDATE public.produtos
           SET estoque = estoque - v_quantidade
         WHERE id = v_produto_id
           AND estoque >= v_quantidade;

        IF NOT FOUND THEN
          RAISE EXCEPTION 'Estoque insuficiente para o produto %.', v_produto_id;
        END IF;
      END IF;
    END LOOP;
  END IF;

  UPDATE public.pedidos
     SET status = p_status_pedido,
         mercado_pago_payment_id = p_payment_id,
         pagamento_status = p_pagamento_status,
         updated_at = timezone('utc'::text, now())
   WHERE id::text = p_pedido_id;
END;
$$;


ALTER FUNCTION public.processar_pagamento_pedido_mp(p_pedido_id text, p_payment_id text, p_pagamento_status text, p_status_pedido text) OWNER TO postgres;

--
-- Name: proteger_pedido_plano(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.proteger_pedido_plano() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare raiz public.pedidos%rowtype; plano public.planos_marmitas%rowtype;
begin
  if tg_op = 'INSERT'
     and (new.plano_id is not null or new.somente_planos or new.checkout_idempotencia is not null or new.meio_pagamento = 'voucher_presencial')
     and current_user in ('anon', 'authenticated') then
    raise exception 'Utilize o checkout de planos.';
  end if;
  if tg_op = 'UPDATE' then
    if (old.plano_id,old.pedido_origem_id,old.entrega_numero,old.somente_planos,old.checkout_idempotencia)
       is distinct from (new.plano_id,new.pedido_origem_id,new.entrega_numero,new.somente_planos,new.checkout_idempotencia) then
      raise exception 'Vínculo do plano é imutável.';
    end if;
    if old.checkout_idempotencia is not null and new.itens is distinct from old.itens then
      raise exception 'Itens do plano contratado são imutáveis.';
    end if;
    if current_user in ('anon','authenticated')
       and (old.plano_id is not null or old.checkout_idempotencia is not null)
       and (old.valor_total,old.pagamento_status,old.entrega_prevista,old.plano_estoque_baixado)
           is distinct from (new.valor_total,new.pagamento_status,new.entrega_prevista,new.plano_estoque_baixado) then
      raise exception 'Utilize as ações de planos para alterar pagamento ou programação.';
    end if;
  end if;
  if new.plano_id is null then
    if new.somente_planos and new.entregador_id is not null then raise exception 'Atribua o entregador às entregas semanais, não ao pedido principal.'; end if;
    if new.somente_planos and new.status = 'Saiu para Entrega' then raise exception 'Inicie a rota nas entregas semanais, não no pedido principal.'; end if;
    if new.somente_planos and new.status = 'Entregue' and old.status is distinct from new.status and (
      not exists(select 1 from public.planos_marmitas p where p.pedido_id=new.id)
      or exists(select 1 from public.planos_marmitas p where p.pedido_id=new.id and p.status<>'Concluído')
      or exists(select 1 from public.pedidos d where d.pedido_origem_id=new.id and d.status<>'Entregue')
    ) then raise exception 'O pedido principal só pode ser concluído após todas as entregas do kit.'; end if;
    return new;
  end if;
  if tg_op = 'INSERT' then return new; end if;
  if new.itens is distinct from old.itens or new.cliente_id is distinct from old.cliente_id then raise exception 'Sabores e cliente da entrega são imutáveis nesta versão.'; end if;
  if old.status in ('Entregue','Cancelado') and new.status is distinct from old.status then raise exception 'Entrega encerrada não pode ser reaberta.'; end if;
  if new.pagamento_status <> 'vinculado' or new.credito_pagamento_id is not null or new.mercado_pago_payment_id is not null or new.cielo_payment_id is not null then raise exception 'A entrega não recebe cobrança própria.'; end if;
  if old.status is not distinct from new.status then return new; end if;
  select * into plano from public.planos_marmitas where id=new.plano_id;
  select * into raiz from public.pedidos where id=new.pedido_origem_id;
  if new.status<>'Cancelado' and plano.status in ('Cancelado','Suspenso') then raise exception 'Plano cancelado ou suspenso.'; end if;
  if new.status in ('Recebido','Em Preparo','Pronta','Saiu para Entrega','Entregue')
     and coalesce(raiz.pagamento_status,'')<>'approved'
     and not (new.entrega_numero=1 and raiz.meio_pagamento='voucher_presencial' and new.status<>'Entregue') then
    raise exception 'Confirme o pagamento integral antes de liberar esta entrega.';
  end if;
  if new.status='Entregue' and old.status<>'Saiu para Entrega'
     and not (new.entrega_metodo_confirmacao='administrador' and public.is_viva_leve_admin()) then
    raise exception 'Inicie a rota antes de confirmar a entrega.';
  end if;
  return new;
end;
$$;


ALTER FUNCTION public.proteger_pedido_plano() OWNER TO postgres;

--
-- Name: reagendar_entrega_admin(bigint, date, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.reagendar_entrega_admin(p_pedido_id bigint, p_data date, p_observacao text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v public.pedidos%rowtype; v_obs text:=nullif(btrim(p_observacao),'');
begin
  if auth.uid() is null or not public.is_viva_leve_admin() then raise exception 'Acesso restrito a administradores.' using errcode='42501'; end if;
  select * into v from public.pedidos where id=p_pedido_id for update;
  if not found or v.somente_planos then raise exception 'Entrega não encontrada.' using errcode='P0002'; end if;
  if v.status in ('Entregue','Cancelado') then raise exception 'Entrega encerrada não pode ser reagendada.' using errcode='23514'; end if;
  if v.status='Saiu para Entrega' then raise exception 'Retire a entrega da rota antes de reagendar.' using errcode='23514'; end if;
  if p_data is null or p_data<(now() at time zone 'America/Sao_Paulo')::date then raise exception 'Escolha uma data válida.' using errcode='22023'; end if;
  update public.pedidos set entrega_prevista=p_data,
    entrega_observacoes=case when v_obs is null then entrega_observacoes else concat_ws(E'\n',nullif(btrim(entrega_observacoes),''),'Reagendamento: '||v_obs) end,
    updated_at=now() where id=v.id;
  insert into public.entregas_historico(pedido_id,evento,status_anterior,status_novo,entregador_anterior_id,entregador_novo_id,ator_id,ator_tipo,detalhes)
  values(v.id,'status_alterado',v.status,v.status,v.entregador_id,v.entregador_id,auth.uid(),'admin',jsonb_build_object('acao_admin','reagendar','data_anterior',v.entrega_prevista,'nova_data',p_data,'observacao',v_obs));
  if v.plano_id is not null then
    insert into public.planos_marmitas_historico(plano_id,pedido_entrega_id,evento,detalhes,ator_id)
    values(v.plano_id,v.id,'reprogramar',jsonb_build_object('data_anterior',v.entrega_prevista,'nova_data',p_data,'motivo',v_obs),auth.uid());
  end if;
  return jsonb_build_object('ok',true,'pedido_id',v.id,'nova_data',p_data);
end;
$$;


ALTER FUNCTION public.reagendar_entrega_admin(p_pedido_id bigint, p_data date, p_observacao text) OWNER TO postgres;

--
-- Name: registrar_data_pagamento_pedido(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.registrar_data_pagamento_pedido() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare
  v_pago boolean;
  v_antes_pago boolean;
begin
  v_pago := lower(coalesce(new.pagamento_status, '')) in ('approved', 'paid', 'pago', 'balcao');
  v_antes_pago := lower(coalesce(old.pagamento_status, '')) in ('approved', 'paid', 'pago', 'balcao');

  if v_pago and (tg_op = 'INSERT' or not v_antes_pago) then
    new.pago_em := coalesce(new.pago_em, now());
  end if;

  return new;
end;
$$;


ALTER FUNCTION public.registrar_data_pagamento_pedido() OWNER TO postgres;

--
-- Name: registrar_fallback_plano_nutri_ai(uuid, text, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.registrar_fallback_plano_nutri_ai(p_requisicao_id uuid, p_reason text, p_result text DEFAULT 'FALLBACK_GENERATED'::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_owner uuid;
  v_week_start date := (
    timezone('America/Sao_Paulo', now())::date
    - (extract(isodow from timezone('America/Sao_Paulo', now()))::integer - 1)
  );
  v_key text := 'nutrition-plan:' || p_requisicao_id::text || ':v1';
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  select user_id into v_owner from public.planos_requisicoes where id = p_requisicao_id;
  if v_owner is null then raise exception 'REQUEST_NOT_FOUND'; end if;
  if v_owner <> v_uid and not public.is_viva_leve_admin() then raise exception 'FORBIDDEN'; end if;

  insert into public.plano_nutri_ai_usage (
    requisicao_id, user_id, idempotency_key, week_start, model,
    status, generation_source, result, fallback_reason, finalized_at
  ) values (
    p_requisicao_id, v_owner, v_key, v_week_start, 'gpt-4.1-mini',
    'FALLBACK', 'FALLBACK', coalesce(nullif(trim(p_result), ''), 'FALLBACK_GENERATED'),
    coalesce(nullif(trim(p_reason), ''), 'UNKNOWN_AI_FAILURE'), now()
  )
  on conflict (idempotency_key) do update
  set status = 'FALLBACK',
      generation_source = 'FALLBACK',
      result = excluded.result,
      fallback_reason = excluded.fallback_reason,
      finalized_at = coalesce(public.plano_nutri_ai_usage.finalized_at, now()),
      updated_at = now();
end;
$$;


ALTER FUNCTION public.registrar_fallback_plano_nutri_ai(p_requisicao_id uuid, p_reason text, p_result text) OWNER TO postgres;

--
-- Name: registrar_voucher_plano(bigint, boolean, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.registrar_voucher_plano(p_entrega_id bigint, p_aprovado boolean, p_referencia text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare d public.pedidos%rowtype; raiz public.pedidos%rowtype; p record; v_item jsonb; v_produto_id bigint; v_quantidade integer;
begin
  select * into d from public.pedidos where id=p_entrega_id;
  if not found or d.plano_id is null then raise exception 'Entrega de plano não encontrada.'; end if;
  if not public.is_viva_leve_admin() and not (public.is_viva_leve_delivery() and d.entregador_id=auth.uid() and d.status='Saiu para Entrega') then raise exception 'Acesso restrito ao responsável pela entrega.' using errcode='42501'; end if;
  select * into raiz from public.pedidos where id=d.pedido_origem_id for update;
  if raiz.meio_pagamento<>'voucher_presencial' or d.entrega_numero<>1 or raiz.pagamento_status='approved' or d.status='Cancelado' then raise exception 'Cobrança presencial não disponível.'; end if;
  if length(trim(coalesce(p_referencia,'')))<3 then raise exception 'Informe a referência/comprovante da transação ou motivo da recusa.'; end if;
  if exists(select 1 from public.planos_marmitas where pedido_id=raiz.id and status='Cancelado') then raise exception 'Pedido com plano cancelado: revise a cobrança com a administração.'; end if;
  for p in select id from public.planos_marmitas where pedido_id=raiz.id loop
    insert into public.planos_marmitas_historico(plano_id,pedido_entrega_id,evento,detalhes,ator_id)
    values(p.id,d.id,case when p_aprovado then 'voucher_confirmado' else 'voucher_recusado' end,jsonb_build_object('referencia',p_referencia,'valor',raiz.valor_total,'bandeira',raiz.voucher_bandeira),auth.uid());
  end loop;
  if p_aprovado then
    -- Itens avulsos de uma sacola mista são baixados uma única vez na confirmação presencial.
    for v_item in select value from jsonb_array_elements(coalesce(raiz.itens,'[]'::jsonb)) loop
      v_produto_id:=nullif(v_item->>'id','')::bigint;
      v_quantidade:=greatest(coalesce(nullif(v_item->>'quantidade','')::integer,0),0);
      if v_produto_id is not null and v_quantidade>0 and exists(select 1 from public.produtos where id=v_produto_id and tipo_produto<>'kit') then
        update public.produtos set estoque=estoque-v_quantidade
         where id=v_produto_id and estoque-estoque_reservado>=v_quantidade;
        if not found then raise exception 'Estoque insuficiente para confirmar o Cartão Alimentação do produto %.',v_produto_id; end if;
      end if;
    end loop;
    update public.pedidos set pagamento_status='approved',status='Recebido' where id=raiz.id;
    perform public.finalizar_cupom_pedido(raiz.id::text);
  end if;
end $$;


ALTER FUNCTION public.registrar_voucher_plano(p_entrega_id bigint, p_aprovado boolean, p_referencia text) OWNER TO postgres;

--
-- Name: reservar_estoque_entrega_voucher(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.reservar_estoque_entrega_voucher() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_item record;
  v_voucher boolean := false;
begin
  if new.plano_id is null or new.pedido_origem_id is null then
    return new;
  end if;

  select raiz.meio_pagamento = 'voucher_presencial'
    into v_voucher
    from public.pedidos raiz
   where raiz.id = new.pedido_origem_id
     and lower(btrim(coalesce(raiz.status, ''))) <> 'cancelado';
  if not found then return new; end if;

  for v_item in
    select (item->>'id')::bigint produto_id,
           sum((item->>'quantidade')::integer)::integer quantidade
      from jsonb_array_elements(new.itens) item
     group by 1 order by 1
  loop
    if v_voucher then
      update public.produtos
         set estoque_reservado = estoque_reservado + v_item.quantidade
       where id = v_item.produto_id
         and ativo and disponivel_kit and tipo_produto = 'avulso'
         and estoque - estoque_reservado >= v_item.quantidade;
    else
      perform 1 from public.produtos
       where id = v_item.produto_id
         and ativo and disponivel_kit and tipo_produto = 'avulso'
         and estoque - estoque_reservado >= v_item.quantidade;
    end if;
    if not found then
      raise exception 'Estoque disponível insuficiente para reservar o produto % do kit.', v_item.produto_id;
    end if;

    if v_voucher then
      insert into public.estoque_reservas_kit
        (pedido_id, pedido_entrega_id, produto_id, quantidade, status)
      values
        (new.pedido_origem_id, new.id, v_item.produto_id, v_item.quantidade, 'reservado');
    end if;
  end loop;
  return new;
end;
$$;


ALTER FUNCTION public.reservar_estoque_entrega_voucher() OWNER TO postgres;

--
-- Name: reservar_estoque_kit_pedido(bigint); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.reservar_estoque_kit_pedido(p_pedido_id bigint) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_produto record;
begin
  perform 1
    from public.pedidos
   where id = p_pedido_id
     and plano_id is null
   for update;
  if not found then
    raise exception 'Pedido principal % não encontrado.', p_pedido_id;
  end if;

  for v_produto in
    with demanda as (
      select (item->>'id')::bigint as produto_id,
             sum((item->>'quantidade')::integer)::integer as quantidade
        from public.pedidos entrega
        cross join lateral jsonb_array_elements(entrega.itens) item
       where entrega.pedido_origem_id = p_pedido_id
         and entrega.plano_id is not null
         and entrega.status <> 'Cancelado'
         and not entrega.plano_estoque_baixado
         and not exists (
           select 1 from public.estoque_reservas_kit reserva
            where reserva.pedido_entrega_id = entrega.id
              and reserva.produto_id = (item->>'id')::bigint
              and reserva.status = 'reservado'
         )
       group by 1
    )
    select demanda.produto_id, demanda.quantidade
      from demanda
     order by demanda.produto_id
  loop
    update public.produtos
       set estoque_reservado = estoque_reservado + v_produto.quantidade
     where id = v_produto.produto_id
       and estoque - estoque_reservado >= v_produto.quantidade;
    if not found then
      raise exception 'Estoque disponível insuficiente para reservar o produto % do kit.', v_produto.produto_id;
    end if;
  end loop;

  insert into public.estoque_reservas_kit
    (pedido_id, pedido_entrega_id, produto_id, quantidade)
  select p_pedido_id,
         entrega.id,
         (item->>'id')::bigint,
         sum((item->>'quantidade')::integer)::integer
    from public.pedidos entrega
    cross join lateral jsonb_array_elements(entrega.itens) item
   where entrega.pedido_origem_id = p_pedido_id
     and entrega.plano_id is not null
     and entrega.status <> 'Cancelado'
     and not entrega.plano_estoque_baixado
     and not exists (
       select 1 from public.estoque_reservas_kit reserva
        where reserva.pedido_entrega_id = entrega.id
          and reserva.produto_id = (item->>'id')::bigint
          and reserva.status = 'reservado'
     )
   group by entrega.id, (item->>'id')::bigint
   order by entrega.id, (item->>'id')::bigint;
end;
$$;


ALTER FUNCTION public.reservar_estoque_kit_pedido(p_pedido_id bigint) OWNER TO postgres;

--
-- Name: respond_trainer_plan_assignment(uuid, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.respond_trainer_plan_assignment(target_assignment_id uuid, response text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare current_user_id uuid:=auth.uid(); assignment_record public.trainer_plan_assignments%rowtype; template_record public.trainer_plan_templates%rowtype; source_day record; target_day_id uuid; target_plan_id uuid; student_profile_id uuid;
begin
 if current_user_id is null then raise exception 'Usuário não autenticado.'; end if;
 if response not in ('accepted','rejected') then raise exception 'Resposta inválida.'; end if;
 select * into assignment_record from public.trainer_plan_assignments where id=target_assignment_id and student_id=current_user_id and status='pending' for update;
 if assignment_record.id is null then raise exception 'Convite não encontrado ou já respondido.'; end if;
 if response='rejected' then update public.trainer_plan_assignments set status='rejected',responded_at=now() where id=target_assignment_id; return null; end if;
 select * into template_record from public.trainer_plan_templates where id=assignment_record.template_id and status='published';
 if template_record.id is null then raise exception 'O plano enviado não está mais disponível.'; end if;
 select id into student_profile_id from public.training_profiles where user_id=current_user_id;
 update public.training_plans set status='archived',updated_at=now() where user_id=current_user_id and status in ('active','paused');
 insert into public.training_plans(user_id,profile_id,level,name,start_date,expected_end_date,duration_weeks,current_week,weekly_frequency,status,generated_by_ai,generation_version,generation_payload,cardio_payload)
 values(current_user_id,student_profile_id,template_record.level,template_record.name,current_date,current_date+(template_record.duration_weeks*7),template_record.duration_weeks,1,template_record.weekly_frequency,'active',false,'trainer-manual-v1',jsonb_build_object('source','trainer','template_id',template_record.id,'trainer_id',template_record.trainer_id,'trainer_name',assignment_record.trainer_name,'schedule_notes',template_record.schedule_notes,'general_notes',template_record.general_notes),jsonb_build_object('source','trainer','recommendations',coalesce(template_record.cardio_recommendations,''))) returning id into target_plan_id;
 for source_day in select * from public.trainer_plan_days where template_id=template_record.id order by order_index loop
  insert into public.training_days(training_plan_id,code,title,order_index,focus,recommended_weekdays) values(target_plan_id,source_day.code,source_day.title,source_day.order_index,source_day.focus,source_day.recommended_weekdays) returning id into target_day_id;
  insert into public.training_day_exercises(training_day_id,exercise_id,substitute_exercise_id,order_index,sets,repetition_min,repetition_max,rest_seconds,advanced_technique,advanced_technique_instructions,notes)
  select target_day_id,e.exercise_id,e.substitute_exercise_id,e.order_index,e.sets,e.repetition_min,e.repetition_max,e.rest_seconds,e.technique,e.intensity_guidance,concat_ws(E'\n',nullif('Carga: '||coalesce(e.load_guidance,''),'Carga: '),e.notes) from public.trainer_plan_exercises e where e.trainer_plan_day_id=source_day.id order by e.order_index;
 end loop;
 update public.trainer_plan_assignments set status='accepted',responded_at=now(),activated_plan_id=target_plan_id where id=target_assignment_id;
 return target_plan_id;
end; $$;


ALTER FUNCTION public.respond_trainer_plan_assignment(target_assignment_id uuid, response text) OWNER TO postgres;

--
-- Name: resumo_plano_nutri_ai_semana(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.resumo_plano_nutri_ai_semana() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_week_start date := (
    timezone('America/Sao_Paulo', now())::date
    - (extract(isodow from timezone('America/Sao_Paulo', now()))::integer - 1)
  );
  v_result jsonb;
begin
  if auth.uid() is null or not public.is_viva_leve_admin() then raise exception 'FORBIDDEN'; end if;
  select jsonb_build_object(
    'week_start', v_week_start,
    'budget_usd', 1.00,
    'spent_usd', coalesce(sum(estimated_cost_usd), 0),
    'reserved_usd', coalesce(sum(reserved_cost_usd) filter (where status = 'RESERVED'), 0),
    'ai_count', count(*) filter (where generation_source = 'AI' and status = 'AI_SUCCESS'),
    'fallback_count', count(*) filter (where generation_source = 'FALLBACK'),
    'average_ai_cost_usd', coalesce(avg(estimated_cost_usd) filter (where status = 'AI_SUCCESS'), 0)
  ) into v_result
  from public.plano_nutri_ai_usage
  where week_start = v_week_start;
  return v_result;
end;
$$;


ALTER FUNCTION public.resumo_plano_nutri_ai_semana() OWNER TO postgres;

--
-- Name: salvar_push_subscription(text, text, text, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.salvar_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_user_agent text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then raise exception 'Faça login para ativar notificações.' using errcode='42501'; end if;
  if nullif(btrim(p_endpoint),'') is null or nullif(btrim(p_p256dh),'') is null or nullif(btrim(p_auth),'') is null then raise exception 'Inscrição Push inválida.' using errcode='22023'; end if;
  insert into public.push_subscriptions(user_id,endpoint,p256dh,auth,user_agent,ativo,atualizado_em)
  values(auth.uid(),p_endpoint,p_p256dh,p_auth,left(p_user_agent,500),true,now())
  on conflict(endpoint) do update set user_id=excluded.user_id,p256dh=excluded.p256dh,auth=excluded.auth,user_agent=excluded.user_agent,ativo=true,atualizado_em=now();
end;
$$;


ALTER FUNCTION public.salvar_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_user_agent text) OWNER TO postgres;

--
-- Name: salvar_push_token_nativo(text, text, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.salvar_push_token_nativo(p_token text, p_plataforma text, p_device_info text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v_token text:=btrim(coalesce(p_token,'')); v_plataforma text:=lower(btrim(coalesce(p_plataforma,'')));
begin
  if auth.uid() is null then raise exception 'Faça login para ativar notificações.' using errcode='42501'; end if;
  if char_length(v_token) not between 20 and 4096 then raise exception 'Token de notificação inválido.' using errcode='22023'; end if;
  if v_plataforma not in ('android','ios') then raise exception 'Plataforma de notificação inválida.' using errcode='22023'; end if;
  insert into public.native_push_tokens(user_id,token,plataforma,device_info,ativo,atualizado_em)
  values(auth.uid(),v_token,v_plataforma,left(p_device_info,500),true,now())
  on conflict(token) do update set user_id=excluded.user_id,plataforma=excluded.plataforma,
    device_info=excluded.device_info,ativo=true,atualizado_em=now();
end;
$$;


ALTER FUNCTION public.salvar_push_token_nativo(p_token text, p_plataforma text, p_device_info text) OWNER TO postgres;

--
-- Name: save_trainer_plan(jsonb); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.save_trainer_plan(plan_payload jsonb) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare current_user_id uuid:=auth.uid(); v_template_id uuid; day_id uuid; day_payload jsonb; exercise_payload jsonb; day_count integer:=0; exercise_count integer:=0; day_exercise_count integer:=0;
begin
 if current_user_id is null or not public.can_manage_training() then raise exception 'Acesso restrito a treinadores e administradores.'; end if;
 if btrim(coalesce(plan_payload->>'name',''))='' then raise exception 'Informe o nome do plano.'; end if;
 v_template_id:=nullif(plan_payload->>'id','')::uuid;
 if v_template_id is null then
  insert into public.trainer_plan_templates(trainer_id,name,level,duration_weeks,weekly_frequency,cardio_recommendations,schedule_notes,general_notes,status)
  values(current_user_id,btrim(plan_payload->>'name'),coalesce(nullif(plan_payload->>'level',''),'personalizado'),greatest(1,least(52,coalesce((plan_payload->>'duration_weeks')::integer,8))),greatest(1,least(7,coalesce((plan_payload->>'weekly_frequency')::integer,3))),nullif(btrim(plan_payload->>'cardio_recommendations'),''),nullif(btrim(plan_payload->>'schedule_notes'),''),nullif(btrim(plan_payload->>'general_notes'),''),'published') returning id into v_template_id;
 else
  if not exists(select 1 from public.trainer_plan_templates t where t.id=v_template_id and (t.trainer_id=current_user_id or public.is_viva_leve_admin())) then raise exception 'Plano não encontrado ou sem permissão.'; end if;
  update public.trainer_plan_templates set name=btrim(plan_payload->>'name'),level=coalesce(nullif(plan_payload->>'level',''),'personalizado'),duration_weeks=greatest(1,least(52,coalesce((plan_payload->>'duration_weeks')::integer,8))),weekly_frequency=greatest(1,least(7,coalesce((plan_payload->>'weekly_frequency')::integer,3))),cardio_recommendations=nullif(btrim(plan_payload->>'cardio_recommendations'),''),schedule_notes=nullif(btrim(plan_payload->>'schedule_notes'),''),general_notes=nullif(btrim(plan_payload->>'general_notes'),''),status='published',updated_at=now() where id=v_template_id;
  delete from public.trainer_plan_days d where d.template_id=v_template_id;
 end if;
 for day_payload in select value from jsonb_array_elements(coalesce(plan_payload->'days','[]'::jsonb)) loop
  day_count:=day_count+1;
  insert into public.trainer_plan_days(template_id,code,title,order_index,focus,recommended_weekdays) values(v_template_id,coalesce(nullif(btrim(day_payload->>'code'),''),chr(64+day_count)),coalesce(nullif(btrim(day_payload->>'title'),''),'Treino '||chr(64+day_count)),day_count,nullif(btrim(day_payload->>'focus'),''),coalesce(day_payload->'recommended_weekdays','[]'::jsonb)) returning id into day_id;
  day_exercise_count:=0;
  for exercise_payload in select value from jsonb_array_elements(coalesce(day_payload->'exercises','[]'::jsonb)) loop
   exercise_count:=exercise_count+1; day_exercise_count:=day_exercise_count+1;
   insert into public.trainer_plan_exercises(trainer_plan_day_id,exercise_id,substitute_exercise_id,order_index,sets,repetition_min,repetition_max,rest_seconds,load_guidance,intensity_guidance,technique,notes)
   values(day_id,(exercise_payload->>'exercise_id')::bigint,nullif(exercise_payload->>'substitute_exercise_id','')::bigint,day_exercise_count,greatest(1,least(20,coalesce((exercise_payload->>'sets')::integer,3))),greatest(1,least(200,coalesce((exercise_payload->>'repetition_min')::integer,8))),greatest(greatest(1,least(200,coalesce((exercise_payload->>'repetition_min')::integer,8))),least(200,coalesce((exercise_payload->>'repetition_max')::integer,12))),greatest(0,least(1800,coalesce((exercise_payload->>'rest_seconds')::integer,90))),nullif(btrim(exercise_payload->>'load_guidance'),''),nullif(btrim(exercise_payload->>'intensity_guidance'),''),nullif(btrim(exercise_payload->>'technique'),''),nullif(btrim(exercise_payload->>'notes'),''));
  end loop;
 end loop;
 if day_count=0 or exercise_count=0 then raise exception 'O plano precisa ter ao menos um treino e um exercício.'; end if;
 return v_template_id;
end; $$;


ALTER FUNCTION public.save_trainer_plan(plan_payload jsonb) OWNER TO postgres;

--
-- Name: set_atualizado_em(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.set_atualizado_em() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
begin
  new.atualizado_em = now();
  return new;
end;
$$;


ALTER FUNCTION public.set_atualizado_em() OWNER TO postgres;

--
-- Name: touch_notification_schedule(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.touch_notification_schedule() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin new.atualizado_em:=now(); return new; end;
$$;


ALTER FUNCTION public.touch_notification_schedule() OWNER TO postgres;

--
-- Name: update_pedidos_updated_at(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.update_pedidos_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  NEW.updated_at = timezone('utc'::text, now());
  RETURN NEW;
END;
$$;


ALTER FUNCTION public.update_pedidos_updated_at() OWNER TO postgres;

--
-- Name: update_user_profiles_updated_at(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.update_user_profiles_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$

BEGIN

  NEW.updated_at = now();

  RETURN NEW;

END;

$$;


ALTER FUNCTION public.update_user_profiles_updated_at() OWNER TO postgres;

--
-- Name: validar_config_planos(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.validar_config_planos() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $_$
begin
  if new.chave<>'planos_config' then return new; end if;
  if jsonb_typeof(new.valor->'dias') is distinct from 'array' or jsonb_typeof(new.valor->'bandeiras') is distinct from 'object'
     or jsonb_typeof(new.valor->'antecedencia_dias') is distinct from 'number' then raise exception 'Configuração de planos inválida.'; end if;
  if (new.valor->>'antecedencia_dias')::int not between 1 and 90 then raise exception 'Antecedência deve ser de 1 a 90 dias.'; end if;
  if exists(select 1 from jsonb_array_elements(new.valor->'dias') d where d::text !~ '^[1-6]$') then raise exception 'Dias permitidos: segunda a sábado.'; end if;
  if exists(select 1 from jsonb_each(new.valor->'bandeiras') b where b.key not in ('Alelo','VR','Ticket','Pluxee') or jsonb_typeof(b.value)<>'boolean') then raise exception 'Bandeiras inválidas.'; end if;
  return new;
end $_$;


ALTER FUNCTION public.validar_config_planos() OWNER TO postgres;

--
-- Name: validar_estoque_itens_pedido(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.validar_estoque_itens_pedido() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_item record;
  v_produto record;
begin
  if new.plano_id is not null then
    if current_user in ('anon', 'authenticated') then
      raise exception 'Utilize o fluxo de planos para criar ou alterar entregas.';
    end if;
    return new;
  end if;

  if jsonb_typeof(new.itens) <> 'array' or jsonb_array_length(new.itens) = 0 then
    raise exception 'O pedido deve conter produtos.';
  end if;

  for v_item in
    select
      (item->>'id')::bigint as produto_id,
      sum((item->>'quantidade')::numeric) as quantidade
    from jsonb_array_elements(new.itens) as item
    group by 1
  loop
    if v_item.produto_id is null
       or v_item.quantidade is null
       or v_item.quantidade <= 0
       or trunc(v_item.quantidade) <> v_item.quantidade then
      raise exception 'Quantidade inválida.';
    end if;

    select produto.*
      into v_produto
      from public.produtos as produto
     where produto.id = v_item.produto_id;

    if not found or not v_produto.ativo then
      raise exception 'Produto indisponível.';
    end if;

    if v_produto.tipo_produto = 'kit' then
      if current_user in ('anon', 'authenticated') then
        raise exception 'Configure os sabores e conclua o plano pelo checkout.';
      end if;
    elsif v_produto.estoque < v_item.quantidade then
      raise exception 'Estoque insuficiente para %.', v_produto.nome;
    end if;
  end loop;

  select jsonb_agg(
           elemento || jsonb_build_object('tipo_produto', produto.tipo_produto)
         )
    into new.itens
    from jsonb_array_elements(new.itens) as elemento
    join public.produtos as produto
      on produto.id = (elemento->>'id')::bigint;

  return new;
exception
  when invalid_text_representation or numeric_value_out_of_range then
    raise exception using
      errcode = '23514',
      message = 'O pedido possui identificador ou quantidade inválida.';
end;
$$;


ALTER FUNCTION public.validar_estoque_itens_pedido() OWNER TO postgres;

--
-- Name: validar_limites_estoque_produto(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.validar_limites_estoque_produto() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.estoque is null or new.estoque < 0 then
    raise exception 'O estoque físico não pode ser negativo.';
  end if;
  if new.estoque_reservado is null or new.estoque_reservado < 0 then
    raise exception 'O estoque reservado não pode ser negativo.';
  end if;
  return new;
end;
$$;


ALTER FUNCTION public.validar_limites_estoque_produto() OWNER TO postgres;

--
-- Name: validar_produto_plano(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.validar_produto_plano() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare c jsonb;
begin
  if tg_op='UPDATE' and new.tipo_produto<>old.tipo_produto and (exists(select 1 from public.planos_marmitas where produto_id=new.id)
    or exists(select 1 from public.pedidos where itens @> jsonb_build_array(jsonb_build_object('id',new.id))
      or itens @> jsonb_build_array(jsonb_build_object('id',new.id::text)))) then
    raise exception 'O tipo de um produto com pedidos não pode ser alterado.';
  end if;
  if new.tipo_produto='kit' then
    c:=new.plano_config;
    if c is null or jsonb_typeof(c)<>'object' or not c ?& array['total_marmitas','entregas','marmitas_por_entrega','intervalo_dias','sabores_min','sabores_max','permite_voucher'] then
      raise exception 'Preencha a configuração do plano.';
    end if;
    if exists(select 1 from unnest(array['total_marmitas','entregas','marmitas_por_entrega','intervalo_dias','sabores_min','sabores_max']) k where jsonb_typeof(c->k) is distinct from 'number' or (c->>k)::numeric<>trunc((c->>k)::numeric)) then raise exception 'Preencha quantidades inteiras para o plano.'; end if;
    if (c->>'total_marmitas')::int not between 1 and 1000 or (c->>'entregas')::int not between 1 and 52
      or (c->>'marmitas_por_entrega')::int < 1
      or (c->>'total_marmitas')::int <> (c->>'entregas')::int * (c->>'marmitas_por_entrega')::int
      or (c->>'intervalo_dias')::int not between 7 and 365 or (c->>'intervalo_dias')::int % 7 <> 0
      or (c->>'sabores_min')::int < 1 or (c->>'sabores_max')::int < (c->>'sabores_min')::int
      or (c->>'sabores_max')::int > (c->>'total_marmitas')::int
      or jsonb_typeof(c->'permite_voucher')<>'boolean' then raise exception 'Quantidades, sabores ou frequência do plano inválidos.'; end if;
    if new.ativo and new.preco<=0 then raise exception 'Defina o preço antes de ativar o plano.'; end if;
    new.disponivel_kit:=false;
  elsif new.disponivel_kit and new.categoria::text<>'Marmitas' then
    raise exception 'Somente marmitas avulsas podem ser sabores de kits.';
  end if;
  return new;
end $$;


ALTER FUNCTION public.validar_produto_plano() OWNER TO postgres;

--
-- Name: entrega_segredo; Type: TABLE; Schema: private; Owner: postgres
--

CREATE TABLE private.entrega_segredo (
    id boolean DEFAULT true NOT NULL,
    segredo bytea NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT entrega_segredo_id_check CHECK ((id = true))
);


ALTER TABLE private.entrega_segredo OWNER TO postgres;

--
-- Name: admin_usuario_roles; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.admin_usuario_roles (
    email text NOT NULL,
    role text NOT NULL,
    nome text DEFAULT ''::text NOT NULL,
    ativo boolean DEFAULT true NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL,
    user_id uuid,
    telefone text,
    observacoes text,
    CONSTRAINT admin_usuario_roles_role_check CHECK ((role = ANY (ARRAY['admin'::text, 'trainer'::text, 'delivery'::text])))
);


ALTER TABLE public.admin_usuario_roles OWNER TO postgres;

--
-- Name: admin_usuarios; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.admin_usuarios (
    email text NOT NULL,
    nome text DEFAULT ''::text NOT NULL,
    ativo boolean DEFAULT true NOT NULL,
    criado_em timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL
);


ALTER TABLE public.admin_usuarios OWNER TO postgres;

--
-- Name: app_config; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.app_config (
    chave text NOT NULL,
    valor jsonb DEFAULT '{}'::jsonb NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL,
    empresa_id uuid
);


ALTER TABLE public.app_config OWNER TO postgres;

--
-- Name: canais_loja; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.canais_loja (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    nome_rede text NOT NULL,
    endereco text NOT NULL,
    ativo boolean DEFAULT true NOT NULL,
    criado_em timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    empresa_id uuid
);


ALTER TABLE public.canais_loja OWNER TO postgres;

--
-- Name: compras_insumos; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.compras_insumos (
    id bigint NOT NULL,
    insumo_id bigint NOT NULL,
    quantidade numeric(10,2) NOT NULL,
    valor_pago numeric(10,2) NOT NULL,
    fornecedor text,
    data_compra date DEFAULT CURRENT_DATE NOT NULL,
    custo_total numeric DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT timezone('utc'::text, now()),
    updated_at timestamp with time zone DEFAULT timezone('utc'::text, now())
);


ALTER TABLE public.compras_insumos OWNER TO postgres;

--
-- Name: compras_insumos_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.compras_insumos ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.compras_insumos_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: creditos_pagamento; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.creditos_pagamento (
    id integer NOT NULL,
    chave character varying(50) NOT NULL,
    valor_origem numeric(10,2) NOT NULL,
    valor_disponivel numeric(10,2) NOT NULL,
    tipo character varying(50) NOT NULL,
    email_restricao character varying(255) DEFAULT NULL::character varying,
    ativo boolean DEFAULT true NOT NULL,
    criado_em timestamp without time zone DEFAULT CURRENT_TIMESTAMP,
    atualizado_em timestamp without time zone DEFAULT CURRENT_TIMESTAMP,
    valor_reservado numeric(12,2) DEFAULT 0 NOT NULL,
    CONSTRAINT creditos_pagamento_tipo_check CHECK (((tipo)::text = ANY ((ARRAY['Devolução'::character varying, 'Bonificação'::character varying, 'Premiação'::character varying, 'Venda Externa'::character varying])::text[]))),
    CONSTRAINT creditos_pagamento_valor_disponivel_check CHECK ((valor_disponivel >= (0)::numeric)),
    CONSTRAINT creditos_pagamento_valor_origem_check CHECK ((valor_origem > (0)::numeric)),
    CONSTRAINT creditos_pagamento_valor_reservado_check CHECK (((valor_reservado >= (0)::numeric) AND (valor_reservado <= valor_disponivel)))
);


ALTER TABLE public.creditos_pagamento OWNER TO postgres;

--
-- Name: creditos_pagamento_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.creditos_pagamento_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public.creditos_pagamento_id_seq OWNER TO postgres;

--
-- Name: creditos_pagamento_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.creditos_pagamento_id_seq OWNED BY public.creditos_pagamento.id;


--
-- Name: creditos_pagamento_movimentos; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.creditos_pagamento_movimentos (
    id bigint NOT NULL,
    credito_id integer NOT NULL,
    pedido_id bigint NOT NULL,
    valor numeric(12,2) NOT NULL,
    status text NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL,
    expira_em timestamp with time zone,
    CONSTRAINT creditos_pagamento_movimentos_status_check CHECK ((status = ANY (ARRAY['reservado'::text, 'consumido'::text, 'liberado'::text]))),
    CONSTRAINT creditos_pagamento_movimentos_valor_check CHECK ((valor > (0)::numeric))
);


ALTER TABLE public.creditos_pagamento_movimentos OWNER TO postgres;

--
-- Name: creditos_pagamento_movimentos_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.creditos_pagamento_movimentos ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.creditos_pagamento_movimentos_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: cupons_desconto; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.cupons_desconto (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    cliente_id uuid NOT NULL,
    percentual_desconto numeric NOT NULL,
    criado_em timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    data_validade timestamp with time zone NOT NULL,
    data_utilizacao timestamp with time zone,
    status text DEFAULT 'aberto'::text NOT NULL,
    CONSTRAINT cupons_desconto_percentual_desconto_check CHECK (((percentual_desconto > (0)::numeric) AND (percentual_desconto <= (100)::numeric))),
    CONSTRAINT cupons_desconto_status_check CHECK ((status = ANY (ARRAY['aberto'::text, 'finalizado'::text])))
);


ALTER TABLE public.cupons_desconto OWNER TO postgres;

--
-- Name: diario_dieta; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.diario_dieta (
    id bigint NOT NULL,
    cliente_id uuid NOT NULL,
    data date DEFAULT CURRENT_DATE NOT NULL,
    kcal_consumidas numeric DEFAULT 0,
    proteinas_g numeric DEFAULT 0,
    carbos_g numeric DEFAULT 0,
    gorduras_g numeric DEFAULT 0
);


ALTER TABLE public.diario_dieta OWNER TO postgres;

--
-- Name: diario_dieta_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.diario_dieta ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.diario_dieta_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: documentos_fiscais; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.documentos_fiscais (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    empresa_id uuid NOT NULL,
    configuracao_id uuid NOT NULL,
    pedido_id bigint NOT NULL,
    provedor text NOT NULL,
    tipo_documento text NOT NULL,
    ambiente text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    idempotency_key uuid DEFAULT gen_random_uuid() NOT NULL,
    numero text,
    serie text,
    chave_acesso text,
    protocolo text,
    provider_document_id text,
    valor_total numeric(14,2) NOT NULL,
    payload_snapshot jsonb DEFAULT '{}'::jsonb NOT NULL,
    resposta_resumo jsonb DEFAULT '{}'::jsonb NOT NULL,
    xml_storage_path text,
    danfe_storage_path text,
    codigo_erro text,
    mensagem_erro text,
    tentativas integer DEFAULT 0 NOT NULL,
    proxima_tentativa_em timestamp with time zone,
    solicitado_por uuid,
    solicitado_em timestamp with time zone DEFAULT now() NOT NULL,
    processando_em timestamp with time zone,
    autorizado_em timestamp with time zone,
    cancelado_em timestamp with time zone,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT documentos_fiscais_ambiente_check CHECK ((ambiente = ANY (ARRAY['homologacao'::text, 'producao'::text]))),
    CONSTRAINT documentos_fiscais_payload_snapshot_check CHECK ((jsonb_typeof(payload_snapshot) = 'object'::text)),
    CONSTRAINT documentos_fiscais_resposta_resumo_check CHECK ((jsonb_typeof(resposta_resumo) = 'object'::text)),
    CONSTRAINT documentos_fiscais_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'processing'::text, 'authorized'::text, 'rejected'::text, 'error'::text, 'cancelled'::text]))),
    CONSTRAINT documentos_fiscais_tentativas_check CHECK ((tentativas >= 0)),
    CONSTRAINT documentos_fiscais_tipo_documento_check CHECK ((tipo_documento = ANY (ARRAY['nfe'::text, 'nfce'::text]))),
    CONSTRAINT documentos_fiscais_valor_total_check CHECK ((valor_total >= (0)::numeric))
);


ALTER TABLE public.documentos_fiscais OWNER TO postgres;

--
-- Name: empresa_auditoria; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.empresa_auditoria (
    id bigint NOT NULL,
    empresa_id uuid NOT NULL,
    administrador_id uuid,
    campo text NOT NULL,
    valor_anterior jsonb,
    valor_novo jsonb,
    alterado_em timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.empresa_auditoria OWNER TO postgres;

--
-- Name: empresa_auditoria_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.empresa_auditoria ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.empresa_auditoria_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: empresas; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.empresas (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    slug text NOT NULL,
    principal boolean DEFAULT false NOT NULL,
    ativo boolean DEFAULT true NOT NULL,
    nome_fantasia text NOT NULL,
    razao_social text,
    cnpj text,
    inscricao_estadual text,
    inscricao_municipal text,
    regime_tributario text,
    email text,
    telefone text,
    whatsapp text,
    site text,
    instagram_url text,
    facebook_url text,
    tiktok_url text,
    youtube_url text,
    linkedin_url text,
    endereco text,
    numero text,
    complemento text,
    bairro text,
    cep text,
    cidade text,
    uf text,
    codigo_municipio_ibge text,
    pais text DEFAULT 'Brasil'::text NOT NULL,
    missao text,
    visao text,
    valores jsonb DEFAULT '[]'::jsonb NOT NULL,
    descricao_empresa text,
    slogan text,
    texto_sobre text,
    mensagem_institucional text,
    descricao_curta_loja text,
    mensagem_rodape text,
    logo_url text,
    simbolo_url text,
    logo_reduzida_url text,
    favicon_url text,
    logo_fundo_claro_url text,
    logo_fundo_escuro_url text,
    imagem_institucional_url text,
    cor_primaria text,
    cor_secundaria text,
    cor_destaque text,
    cor_fundo text,
    cor_texto text,
    cor_botao text,
    cor_texto_botao text,
    seo_titulo text,
    seo_descricao text,
    seo_imagem_url text,
    seo_nome_empresa text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT empresas_cep_check CHECK (((cep IS NULL) OR (cep ~ '^[0-9]{8}$'::text))),
    CONSTRAINT empresas_cnpj_check CHECK (((cnpj IS NULL) OR (cnpj ~ '^[0-9]{14}$'::text))),
    CONSTRAINT empresas_codigo_municipio_ibge_check CHECK (((codigo_municipio_ibge IS NULL) OR (codigo_municipio_ibge ~ '^[0-9]{7}$'::text))),
    CONSTRAINT empresas_cor_botao_check CHECK (((cor_botao IS NULL) OR (cor_botao ~ '^#[0-9A-Fa-f]{6}$'::text))),
    CONSTRAINT empresas_cor_destaque_check CHECK (((cor_destaque IS NULL) OR (cor_destaque ~ '^#[0-9A-Fa-f]{6}$'::text))),
    CONSTRAINT empresas_cor_fundo_check CHECK (((cor_fundo IS NULL) OR (cor_fundo ~ '^#[0-9A-Fa-f]{6}$'::text))),
    CONSTRAINT empresas_cor_primaria_check CHECK (((cor_primaria IS NULL) OR (cor_primaria ~ '^#[0-9A-Fa-f]{6}$'::text))),
    CONSTRAINT empresas_cor_secundaria_check CHECK (((cor_secundaria IS NULL) OR (cor_secundaria ~ '^#[0-9A-Fa-f]{6}$'::text))),
    CONSTRAINT empresas_cor_texto_botao_check CHECK (((cor_texto_botao IS NULL) OR (cor_texto_botao ~ '^#[0-9A-Fa-f]{6}$'::text))),
    CONSTRAINT empresas_cor_texto_check CHECK (((cor_texto IS NULL) OR (cor_texto ~ '^#[0-9A-Fa-f]{6}$'::text))),
    CONSTRAINT empresas_nome_fantasia_check CHECK (((length(btrim(nome_fantasia)) >= 2) AND (length(btrim(nome_fantasia)) <= 120))),
    CONSTRAINT empresas_slug_check CHECK ((slug ~ '^[a-z0-9]+(?:-[a-z0-9]+)*$'::text)),
    CONSTRAINT empresas_uf_check CHECK (((uf IS NULL) OR (uf ~ '^[A-Z]{2}$'::text))),
    CONSTRAINT empresas_valores_check CHECK ((jsonb_typeof(valores) = 'array'::text))
);


ALTER TABLE public.empresas OWNER TO postgres;

--
-- Name: entregas_historico; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.entregas_historico (
    id bigint NOT NULL,
    pedido_id bigint NOT NULL,
    evento text NOT NULL,
    status_anterior text,
    status_novo text,
    entregador_anterior_id uuid,
    entregador_novo_id uuid,
    ator_id uuid,
    ator_tipo text NOT NULL,
    metodo_confirmacao text,
    detalhes jsonb DEFAULT '{}'::jsonb NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT entregas_historico_ator_tipo_check CHECK ((ator_tipo = ANY (ARRAY['admin'::text, 'delivery'::text, 'client'::text, 'system'::text]))),
    CONSTRAINT entregas_historico_evento_check CHECK ((evento = ANY (ARRAY['atribuido'::text, 'reatribuido'::text, 'atribuicao_removida'::text, 'saiu_para_entrega'::text, 'entregue'::text, 'status_alterado'::text, 'tentativa_codigo_invalido'::text])))
);


ALTER TABLE public.entregas_historico OWNER TO postgres;

--
-- Name: entregas_historico_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.entregas_historico ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.entregas_historico_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: estoque_reservas_kit; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.estoque_reservas_kit (
    id bigint NOT NULL,
    pedido_id bigint NOT NULL,
    pedido_entrega_id bigint NOT NULL,
    produto_id bigint NOT NULL,
    quantidade integer NOT NULL,
    status text DEFAULT 'reservado'::text NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT estoque_reservas_kit_quantidade_check CHECK ((quantidade > 0)),
    CONSTRAINT estoque_reservas_kit_status_check CHECK ((status = ANY (ARRAY['reservado'::text, 'consumido'::text, 'liberado'::text])))
);


ALTER TABLE public.estoque_reservas_kit OWNER TO postgres;

--
-- Name: estoque_reservas_kit_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.estoque_reservas_kit ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.estoque_reservas_kit_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: exercise_catalog; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.exercise_catalog (
    id bigint NOT NULL,
    name text NOT NULL,
    slug text NOT NULL,
    primary_muscle_group text NOT NULL,
    secondary_muscle_groups jsonb DEFAULT '[]'::jsonb NOT NULL,
    environment text NOT NULL,
    equipment text,
    movement_pattern text,
    technical_level text,
    unilateral boolean DEFAULT false NOT NULL,
    instructions text,
    precautions text,
    substitution_tags jsonb DEFAULT '[]'::jsonb NOT NULL,
    video_url text,
    video_thumbnail_url text,
    video_duration integer,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    similarity_group text,
    is_compound boolean DEFAULT false NOT NULL,
    exercise_order_priority smallint DEFAULT 50 NOT NULL,
    audience text DEFAULT 'todos'::text NOT NULL,
    advanced_technique_tags jsonb DEFAULT '[]'::jsonb NOT NULL,
    CONSTRAINT exercise_catalog_audience_check CHECK ((audience = ANY (ARRAY['todos'::text, 'feminino'::text, 'masculino'::text])))
);


ALTER TABLE public.exercise_catalog OWNER TO postgres;

--
-- Name: exercise_substitutions; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.exercise_substitutions (
    id bigint NOT NULL,
    exercise_id bigint NOT NULL,
    substitute_exercise_id bigint NOT NULL,
    reason text DEFAULT 'Mesmo grupo muscular e padrao de movimento, com equipamento alternativo.'::text NOT NULL,
    priority integer DEFAULT 100 NOT NULL,
    source_url text,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT exercise_substitutions_different CHECK ((exercise_id <> substitute_exercise_id))
);


ALTER TABLE public.exercise_substitutions OWNER TO postgres;

--
-- Name: exercise_substitutions_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.exercise_substitutions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.exercise_substitutions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: financeiro_categorias; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.financeiro_categorias (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tipo text NOT NULL,
    nome text NOT NULL,
    ativo boolean DEFAULT true NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT financeiro_categorias_nome_check CHECK ((length(TRIM(BOTH FROM nome)) > 0)),
    CONSTRAINT financeiro_categorias_tipo_check CHECK ((tipo = ANY (ARRAY['insumo'::text, 'operacional'::text, 'investimento'::text])))
);


ALTER TABLE public.financeiro_categorias OWNER TO postgres;

--
-- Name: financeiro_centros_custo; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.financeiro_centros_custo (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    nome text NOT NULL,
    ativo boolean DEFAULT true NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT financeiro_centros_custo_nome_check CHECK ((length(TRIM(BOTH FROM nome)) > 0))
);


ALTER TABLE public.financeiro_centros_custo OWNER TO postgres;

--
-- Name: financeiro_fornecedores; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.financeiro_fornecedores (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    nome_razao_social text NOT NULL,
    cpf_cnpj text,
    telefone text,
    observacao text,
    ativo boolean DEFAULT true NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT financeiro_fornecedores_nome_razao_social_check CHECK ((length(TRIM(BOTH FROM nome_razao_social)) > 0))
);


ALTER TABLE public.financeiro_fornecedores OWNER TO postgres;

--
-- Name: financeiro_lancamentos; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.financeiro_lancamentos (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tipo text NOT NULL,
    categoria_id uuid NOT NULL,
    centro_custo_id uuid,
    fornecedor_id uuid,
    descricao text NOT NULL,
    numero_documento text,
    data_compra date DEFAULT CURRENT_DATE NOT NULL,
    valor_total numeric(14,2) NOT NULL,
    forma_pagamento text,
    condicao_pagamento text DEFAULT 'avista'::text NOT NULL,
    quantidade_parcelas integer DEFAULT 1 NOT NULL,
    status text DEFAULT 'pendente'::text NOT NULL,
    observacoes text,
    anexo_path text,
    recorrente boolean DEFAULT false NOT NULL,
    frequencia_recorrencia text,
    proxima_recorrencia date,
    insumo_id bigint,
    quantidade_insumo numeric(14,3),
    custo_unitario numeric(14,4),
    criado_por uuid DEFAULT auth.uid() NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT financeiro_lancamentos_check CHECK ((((recorrente = false) AND (frequencia_recorrencia IS NULL)) OR ((recorrente = true) AND (frequencia_recorrencia IS NOT NULL)))),
    CONSTRAINT financeiro_lancamentos_check1 CHECK ((((condicao_pagamento = 'avista'::text) AND (quantidade_parcelas = 1)) OR ((condicao_pagamento = 'parcelado'::text) AND (quantidade_parcelas >= 2)))),
    CONSTRAINT financeiro_lancamentos_condicao_pagamento_check CHECK ((condicao_pagamento = ANY (ARRAY['avista'::text, 'parcelado'::text]))),
    CONSTRAINT financeiro_lancamentos_descricao_check CHECK ((length(TRIM(BOTH FROM descricao)) > 0)),
    CONSTRAINT financeiro_lancamentos_forma_pagamento_check CHECK (((forma_pagamento IS NULL) OR (forma_pagamento = ANY (ARRAY['pix'::text, 'dinheiro'::text, 'cartao_debito'::text, 'cartao_credito'::text, 'boleto'::text, 'transferencia'::text, 'outro'::text])))),
    CONSTRAINT financeiro_lancamentos_frequencia_recorrencia_check CHECK (((frequencia_recorrencia IS NULL) OR (frequencia_recorrencia = ANY (ARRAY['semanal'::text, 'mensal'::text, 'anual'::text])))),
    CONSTRAINT financeiro_lancamentos_quantidade_parcelas_check CHECK (((quantidade_parcelas >= 1) AND (quantidade_parcelas <= 120))),
    CONSTRAINT financeiro_lancamentos_status_check CHECK ((status = ANY (ARRAY['pendente'::text, 'pago'::text, 'cancelado'::text]))),
    CONSTRAINT financeiro_lancamentos_tipo_check CHECK ((tipo = ANY (ARRAY['insumo'::text, 'operacional'::text, 'investimento'::text]))),
    CONSTRAINT financeiro_lancamentos_valor_total_check CHECK ((valor_total > (0)::numeric))
);


ALTER TABLE public.financeiro_lancamentos OWNER TO postgres;

--
-- Name: financeiro_parcelas; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.financeiro_parcelas (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    lancamento_id uuid NOT NULL,
    numero_parcela integer NOT NULL,
    total_parcelas integer NOT NULL,
    valor numeric(14,2) NOT NULL,
    data_vencimento date NOT NULL,
    data_pagamento date,
    forma_pagamento text,
    status text DEFAULT 'pendente'::text NOT NULL,
    pago_por uuid,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT financeiro_parcelas_check CHECK ((((status = 'pago'::text) AND (data_pagamento IS NOT NULL)) OR (status <> 'pago'::text))),
    CONSTRAINT financeiro_parcelas_forma_pagamento_check CHECK (((forma_pagamento IS NULL) OR (forma_pagamento = ANY (ARRAY['pix'::text, 'dinheiro'::text, 'cartao_debito'::text, 'cartao_credito'::text, 'boleto'::text, 'transferencia'::text, 'outro'::text])))),
    CONSTRAINT financeiro_parcelas_numero_parcela_check CHECK ((numero_parcela > 0)),
    CONSTRAINT financeiro_parcelas_status_check CHECK ((status = ANY (ARRAY['pendente'::text, 'pago'::text, 'cancelado'::text]))),
    CONSTRAINT financeiro_parcelas_total_parcelas_check CHECK ((total_parcelas > 0)),
    CONSTRAINT financeiro_parcelas_valor_check CHECK ((valor > (0)::numeric))
);


ALTER TABLE public.financeiro_parcelas OWNER TO postgres;

--
-- Name: pedidos; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.pedidos (
    id bigint NOT NULL,
    cliente_id uuid,
    endereco_entrega text,
    itens jsonb NOT NULL,
    valor_total numeric NOT NULL,
    status text DEFAULT 'Pendente'::text,
    criado_em timestamp with time zone DEFAULT timezone('utc'::text, now()),
    created_at timestamp with time zone DEFAULT timezone('utc'::text, now()),
    updated_at timestamp with time zone DEFAULT timezone('utc'::text, now()),
    endereco text DEFAULT ''::text,
    total numeric DEFAULT 0 NOT NULL,
    mercado_pago_preference_id text,
    mercado_pago_payment_id text,
    pagamento_status text,
    subtotal_produtos numeric DEFAULT 0 NOT NULL,
    valor_frete numeric DEFAULT 0 NOT NULL,
    desconto_percentual numeric DEFAULT 0 NOT NULL,
    desconto_valor numeric DEFAULT 0 NOT NULL,
    cupom_id uuid,
    tipo_venda text DEFAULT 'online'::text NOT NULL,
    cliente_nome_balcao text,
    cliente_telefone_balcao text,
    observacoes_balcao text,
    mercado_pago_status_detail text,
    meio_pagamento text,
    cielo_payment_id text,
    cielo_tid text,
    cielo_status integer,
    cielo_return_code text,
    cielo_return_message text,
    credito_pagamento_id integer,
    credito_valor_aplicado numeric(12,2) DEFAULT 0 NOT NULL,
    credito_valor_original numeric(12,2),
    credito_status text,
    pago_em timestamp with time zone,
    entregador_id uuid,
    entrega_atribuida_em timestamp with time zone,
    saiu_entrega_em timestamp with time zone,
    entregue_em timestamp with time zone,
    entrega_metodo_confirmacao text,
    entrega_confirmada_por uuid,
    entrega_observacoes text,
    entrega_janela text,
    entrega_codigo_salt uuid,
    entrega_codigo_hash bytea,
    entrega_codigo_gerado_em timestamp with time zone,
    entrega_codigo_utilizado_em timestamp with time zone,
    entrega_tentativas_codigo integer DEFAULT 0 NOT NULL,
    entrega_bloqueado_ate timestamp with time zone,
    plano_id uuid,
    pedido_origem_id bigint,
    entrega_numero integer,
    entrega_prevista date,
    plano_estoque_baixado boolean DEFAULT false NOT NULL,
    somente_planos boolean DEFAULT false NOT NULL,
    voucher_bandeira text,
    checkout_idempotencia uuid,
    cancelado_admin_em timestamp with time zone,
    cancelado_admin_por uuid,
    cancelamento_admin_motivo text,
    cancelamento_gateway jsonb,
    status_pagamento_operacional text GENERATED ALWAYS AS (
CASE
    WHEN ((meio_pagamento = 'voucher_presencial'::text) AND (lower(btrim(COALESCE(pagamento_status, ''::text))) <> ALL (ARRAY['approved'::text, 'paid'::text, 'pago'::text, 'balcao'::text]))) THEN 'PAGAMENTO_NA_ENTREGA'::text
    WHEN (lower(btrim(COALESCE(pagamento_status, ''::text))) = ANY (ARRAY['approved'::text, 'paid'::text, 'pago'::text, 'balcao'::text])) THEN 'PAGO'::text
    WHEN (lower(btrim(COALESCE(pagamento_status, ''::text))) = ANY (ARRAY['refunded'::text, 'charged_back'::text])) THEN 'ESTORNADO'::text
    WHEN (lower(btrim(COALESCE(pagamento_status, ''::text))) = 'rejected'::text) THEN 'RECUSADO'::text
    WHEN (lower(btrim(COALESCE(pagamento_status, ''::text))) = ANY (ARRAY['cancelled'::text, 'canceled'::text, 'expired'::text])) THEN 'CANCELADO'::text
    WHEN (lower(btrim(COALESCE(pagamento_status, ''::text))) = ANY (ARRAY['pending'::text, 'in_process'::text, 'authorized'::text])) THEN 'PENDENTE_ONLINE'::text
    WHEN (lower(btrim(COALESCE(pagamento_status, ''::text))) = 'vinculado'::text) THEN 'VINCULADO'::text
    ELSE 'NAO_INFORMADO'::text
END) STORED,
    status_entrega_operacional text GENERATED ALWAYS AS (
CASE
    WHEN (lower(btrim(COALESCE(status, ''::text))) = 'cancelado'::text) THEN 'CANCELADA'::text
    WHEN (lower(btrim(COALESCE(status, ''::text))) = 'entregue'::text) THEN 'ENTREGUE'::text
    WHEN (lower(btrim(COALESCE(status, ''::text))) = 'saiu para entrega'::text) THEN 'EM_ROTA'::text
    WHEN (lower(btrim(COALESCE(status, ''::text))) = ANY (ARRAY['não entregue'::text, 'nao entregue'::text])) THEN 'NAO_ENTREGUE'::text
    WHEN (lower(btrim(COALESCE(status, ''::text))) = 'pronta'::text) THEN 'PRONTA'::text
    WHEN (entregador_id IS NOT NULL) THEN 'ATRIBUIDA'::text
    ELSE 'PROGRAMADA'::text
END) STORED,
    analytics_sessao_id uuid,
    analytics_first_touch jsonb DEFAULT '{}'::jsonb NOT NULL,
    analytics_last_touch jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT pedidos_credito_status_check CHECK (((credito_status IS NULL) OR (credito_status = ANY (ARRAY['reservado'::text, 'consumido'::text, 'liberado'::text])))),
    CONSTRAINT pedidos_credito_valor_aplicado_check CHECK ((credito_valor_aplicado >= (0)::numeric)),
    CONSTRAINT pedidos_entrega_metodo_confirmacao_check CHECK (((entrega_metodo_confirmacao IS NULL) OR (entrega_metodo_confirmacao = ANY (ARRAY['codigo_entregador'::text, 'cliente'::text, 'administrador'::text])))),
    CONSTRAINT pedidos_plano_entrega_check CHECK ((((plano_id IS NULL) AND (pedido_origem_id IS NULL) AND (entrega_numero IS NULL)) OR ((plano_id IS NOT NULL) AND (pedido_origem_id IS NOT NULL) AND (entrega_numero > 0) AND (entrega_prevista IS NOT NULL) AND (valor_total = (0)::numeric) AND (total = (0)::numeric) AND (subtotal_produtos = (0)::numeric) AND (valor_frete = (0)::numeric)))),
    CONSTRAINT pedidos_tipo_venda_check CHECK ((tipo_venda = ANY (ARRAY['online'::text, 'balcao'::text])))
);


ALTER TABLE public.pedidos OWNER TO postgres;

--
-- Name: financeiro_receitas; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.financeiro_receitas WITH (security_invoker='true') AS
 SELECT id AS pedido_id,
    pago_em AS data_recebimento,
    round(COALESCE(credito_valor_original, valor_total, total, (0)::numeric), 2) AS valor,
    meio_pagamento,
    pagamento_status,
    status AS status_pedido,
    cliente_id
   FROM public.pedidos p
  WHERE ((pago_em IS NOT NULL) AND (lower(COALESCE(pagamento_status, ''::text)) = ANY (ARRAY['approved'::text, 'paid'::text, 'pago'::text, 'balcao'::text])) AND (lower(COALESCE(status, ''::text)) <> ALL (ARRAY['cancelado'::text, 'cancelada'::text, 'cancelled'::text, 'refunded'::text, 'estornado'::text, 'estornada'::text])));


ALTER VIEW public.financeiro_receitas OWNER TO postgres;

--
-- Name: fiscal_configuracoes; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fiscal_configuracoes (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    empresa_id uuid NOT NULL,
    modo text DEFAULT 'disabled'::text NOT NULL,
    provedor text DEFAULT 'dotcompany'::text NOT NULL,
    ambiente text DEFAULT 'homologacao'::text NOT NULL,
    tipo_documento_padrao text DEFAULT 'nfce'::text NOT NULL,
    serie_nfe text,
    serie_nfce text,
    provider_emitter_ref text,
    api_token_secret_name text DEFAULT 'DOTCOMPANY_API_TOKEN'::text NOT NULL,
    webhook_secret_name text DEFAULT 'DOTCOMPANY_WEBHOOK_SECRET'::text NOT NULL,
    max_tentativas integer DEFAULT 4 NOT NULL,
    ativo boolean DEFAULT true NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_por uuid,
    CONSTRAINT fiscal_configuracoes_ambiente_check CHECK ((ambiente = ANY (ARRAY['homologacao'::text, 'producao'::text]))),
    CONSTRAINT fiscal_configuracoes_max_tentativas_check CHECK (((max_tentativas >= 1) AND (max_tentativas <= 10))),
    CONSTRAINT fiscal_configuracoes_modo_check CHECK ((modo = ANY (ARRAY['disabled'::text, 'manual'::text, 'automatic'::text]))),
    CONSTRAINT fiscal_configuracoes_provedor_check CHECK ((provedor = 'dotcompany'::text)),
    CONSTRAINT fiscal_configuracoes_tipo_documento_padrao_check CHECK ((tipo_documento_padrao = ANY (ARRAY['nfe'::text, 'nfce'::text])))
);


ALTER TABLE public.fiscal_configuracoes OWNER TO postgres;

--
-- Name: fiscal_eventos; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fiscal_eventos (
    id bigint NOT NULL,
    documento_fiscal_id uuid NOT NULL,
    evento text NOT NULL,
    ator_id uuid,
    detalhes jsonb DEFAULT '{}'::jsonb NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT fiscal_eventos_detalhes_check CHECK ((jsonb_typeof(detalhes) = 'object'::text)),
    CONSTRAINT fiscal_eventos_evento_check CHECK ((evento = ANY (ARRAY['created'::text, 'processing'::text, 'authorized'::text, 'rejected'::text, 'error'::text, 'retry_scheduled'::text, 'cancel_requested'::text, 'cancelled'::text, 'webhook_received'::text])))
);


ALTER TABLE public.fiscal_eventos OWNER TO postgres;

--
-- Name: fiscal_eventos_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.fiscal_eventos ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.fiscal_eventos_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: fiscal_webhook_eventos; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fiscal_webhook_eventos (
    event_id text NOT NULL,
    provedor text DEFAULT 'dotcompany'::text NOT NULL,
    tipo text NOT NULL,
    documento_fiscal_id uuid,
    payload_resumo jsonb DEFAULT '{}'::jsonb NOT NULL,
    recebido_em timestamp with time zone DEFAULT now() NOT NULL,
    processado_em timestamp with time zone,
    CONSTRAINT fiscal_webhook_eventos_payload_resumo_check CHECK ((jsonb_typeof(payload_resumo) = 'object'::text))
);


ALTER TABLE public.fiscal_webhook_eventos OWNER TO postgres;

--
-- Name: historico_refeicoes; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.historico_refeicoes (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    cliente_id uuid NOT NULL,
    data_consumo date DEFAULT CURRENT_DATE,
    tipo_refeicao text NOT NULL,
    nome_alimento text NOT NULL,
    kcal numeric DEFAULT 0,
    proteinas numeric DEFAULT 0,
    carboidratos numeric DEFAULT 0,
    gorduras numeric DEFAULT 0,
    created_at timestamp with time zone DEFAULT now(),
    gramas numeric DEFAULT 100 NOT NULL
);


ALTER TABLE public.historico_refeicoes OWNER TO postgres;

--
-- Name: insumos; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.insumos (
    id bigint NOT NULL,
    nome text NOT NULL,
    unidade_medida text NOT NULL,
    estoque_atual numeric(10,2) DEFAULT 0.0 NOT NULL,
    estoque_minimo numeric(10,2) DEFAULT 0.0 NOT NULL,
    unidade text DEFAULT 'un'::text NOT NULL,
    quantidade_estoque numeric DEFAULT 0 NOT NULL,
    custo_unitario numeric DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT timezone('utc'::text, now()),
    updated_at timestamp with time zone DEFAULT timezone('utc'::text, now())
);


ALTER TABLE public.insumos OWNER TO postgres;

--
-- Name: insumos_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.insumos ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.insumos_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: itens_pedido; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.itens_pedido (
    id bigint NOT NULL,
    pedido_id bigint NOT NULL,
    produto_id bigint NOT NULL,
    quantidade integer NOT NULL,
    preco_unitario numeric(10,2) NOT NULL
);


ALTER TABLE public.itens_pedido OWNER TO postgres;

--
-- Name: itens_pedido_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.itens_pedido ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.itens_pedido_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: loja_acessos; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.loja_acessos (
    id bigint NOT NULL,
    sessao_id uuid NOT NULL,
    acessado_em timestamp with time zone DEFAULT now() NOT NULL,
    user_id uuid,
    utm_source text,
    utm_medium text,
    utm_campaign text,
    utm_content text,
    utm_term text,
    fbclid text,
    fbc text,
    fbp text,
    referrer text,
    landing_page text,
    ultima_pagina text,
    first_touch jsonb DEFAULT '{}'::jsonb NOT NULL,
    last_touch jsonb DEFAULT '{}'::jsonb NOT NULL,
    meta_consent boolean DEFAULT false NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.loja_acessos OWNER TO postgres;

--
-- Name: loja_acessos_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.loja_acessos ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.loja_acessos_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: loja_eventos; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.loja_eventos (
    id bigint NOT NULL,
    event_id uuid DEFAULT gen_random_uuid() NOT NULL,
    event_name text NOT NULL,
    sessao_id uuid,
    user_id uuid,
    produto_id bigint,
    pedido_id bigint,
    pagina text,
    origem text DEFAULT 'browser'::text NOT NULL,
    propriedades jsonb DEFAULT '{}'::jsonb NOT NULL,
    ocorrido_em timestamp with time zone DEFAULT now() NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT loja_eventos_event_name_check CHECK ((event_name = ANY (ARRAY['store_visit'::text, 'product_impression'::text, 'product_click'::text, 'product_view'::text, 'add_to_cart'::text, 'checkout_started'::text, 'payment_started'::text, 'purchase'::text, 'whatsapp_click'::text, 'instagram_click'::text]))),
    CONSTRAINT loja_eventos_origem_check CHECK ((origem = ANY (ARRAY['browser'::text, 'server'::text]))),
    CONSTRAINT loja_eventos_propriedades_objeto_check CHECK ((jsonb_typeof(propriedades) = 'object'::text))
);


ALTER TABLE public.loja_eventos OWNER TO postgres;

--
-- Name: loja_eventos_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.loja_eventos ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.loja_eventos_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: marketing_ai_budget_alerts; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_ai_budget_alerts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    cycle_month date NOT NULL,
    level text NOT NULL,
    threshold_usd numeric(12,6) NOT NULL,
    observed_cost_usd numeric(12,6) NOT NULL,
    message text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT marketing_ai_budget_alerts_level_check CHECK ((level = ANY (ARRAY['75_PERCENT'::text, '90_PERCENT'::text, 'HARD_LIMIT'::text])))
);


ALTER TABLE public.marketing_ai_budget_alerts OWNER TO postgres;

--
-- Name: marketing_ai_budget_settings; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_ai_budget_settings (
    singleton boolean DEFAULT true NOT NULL,
    monthly_limit_usd numeric(12,6) DEFAULT 12 NOT NULL,
    alert_75_usd numeric(12,6) DEFAULT 9 NOT NULL,
    alert_90_usd numeric(12,6) DEFAULT 10.8 NOT NULL,
    usd_brl_reference numeric(12,4),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT marketing_ai_budget_settings_alert_75_usd_check CHECK ((alert_75_usd > (0)::numeric)),
    CONSTRAINT marketing_ai_budget_settings_alert_90_usd_check CHECK ((alert_90_usd > (0)::numeric)),
    CONSTRAINT marketing_ai_budget_settings_check CHECK (((alert_75_usd < alert_90_usd) AND (alert_90_usd < monthly_limit_usd))),
    CONSTRAINT marketing_ai_budget_settings_monthly_limit_usd_check CHECK ((monthly_limit_usd > (0)::numeric)),
    CONSTRAINT marketing_ai_budget_settings_singleton_check CHECK (singleton)
);


ALTER TABLE public.marketing_ai_budget_settings OWNER TO postgres;

--
-- Name: marketing_ai_usage_allocations; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_ai_usage_allocations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    usage_id uuid NOT NULL,
    content_id uuid NOT NULL,
    card_id uuid,
    allocation_type text NOT NULL,
    allocated_cost_usd numeric(12,6) NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT marketing_ai_usage_allocations_allocated_cost_usd_check CHECK ((allocated_cost_usd >= (0)::numeric)),
    CONSTRAINT marketing_ai_usage_allocations_allocation_type_check CHECK ((allocation_type = ANY (ARRAY['PROPOSAL'::text, 'CARD'::text, 'REGENERATION'::text])))
);


ALTER TABLE public.marketing_ai_usage_allocations OWNER TO postgres;

--
-- Name: marketing_assets; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_assets (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    content_id uuid NOT NULL,
    storage_path text NOT NULL,
    mime_type text NOT NULL,
    alt_text text,
    width integer,
    height integer,
    sort_order integer DEFAULT 0 NOT NULL,
    created_by text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    source text DEFAULT 'MANUAL'::text NOT NULL,
    generation_job_id uuid,
    sha256 text,
    version integer DEFAULT 1 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    generation_prompt text,
    provider_asset_id text,
    product_asset_id uuid,
    CONSTRAINT marketing_assets_source_check CHECK ((source = ANY (ARRAY['MANUAL'::text, 'AI_GENERATED'::text, 'OFFICIAL_BRAND'::text, 'COMPOSED_REAL_PHOTO'::text])))
);


ALTER TABLE public.marketing_assets OWNER TO postgres;

--
-- Name: marketing_audit_logs; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_audit_logs (
    id bigint NOT NULL,
    actor_email text,
    actor_type text DEFAULT 'user'::text NOT NULL,
    action text NOT NULL,
    entity_type text NOT NULL,
    entity_id text,
    previous_state jsonb,
    next_state jsonb,
    correlation_id uuid DEFAULT gen_random_uuid() NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT marketing_audit_logs_actor_type_check CHECK ((actor_type = ANY (ARRAY['user'::text, 'agent'::text, 'system'::text])))
);


ALTER TABLE public.marketing_audit_logs OWNER TO postgres;

--
-- Name: marketing_audit_logs_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_audit_logs ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.marketing_audit_logs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: marketing_brand_assets; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_brand_assets (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    brand_profile_id uuid NOT NULL,
    asset_type text NOT NULL,
    storage_path text NOT NULL,
    mime_type text NOT NULL,
    sha256 text NOT NULL,
    original_filename text NOT NULL,
    width integer NOT NULL,
    height integer NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT marketing_brand_assets_asset_type_check CHECK ((asset_type = ANY (ARRAY['LOGO'::text, 'MASCOT'::text])))
);


ALTER TABLE public.marketing_brand_assets OWNER TO postgres;

--
-- Name: marketing_brand_profiles; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_brand_profiles (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    positioning text NOT NULL,
    audience text NOT NULL,
    voice jsonb DEFAULT '{}'::jsonb NOT NULL,
    palette jsonb DEFAULT '{}'::jsonb NOT NULL,
    products jsonb DEFAULT '[]'::jsonb NOT NULL,
    constraints jsonb DEFAULT '[]'::jsonb NOT NULL,
    active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.marketing_brand_profiles OWNER TO postgres;

--
-- Name: marketing_campaigns; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_campaigns (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    description text,
    starts_at timestamp with time zone,
    ends_at timestamp with time zone,
    active boolean DEFAULT true NOT NULL,
    created_by text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT marketing_campaigns_check CHECK (((ends_at IS NULL) OR (starts_at IS NULL) OR (ends_at >= starts_at)))
);


ALTER TABLE public.marketing_campaigns OWNER TO postgres;

--
-- Name: marketing_comments; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_comments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    instagram_comment_id text NOT NULL,
    instagram_media_id text NOT NULL,
    username text,
    body text NOT NULL,
    commented_at timestamp with time zone,
    sentiment text,
    hidden boolean DEFAULT false NOT NULL,
    synced_at timestamp with time zone DEFAULT now() NOT NULL,
    status text DEFAULT 'VISIBLE'::text NOT NULL,
    origin text DEFAULT 'instagram'::text NOT NULL,
    raw_snapshot jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT marketing_comments_origin_check CHECK ((origin = 'instagram'::text)),
    CONSTRAINT marketing_comments_status_check CHECK ((status = ANY (ARRAY['VISIBLE'::text, 'HIDDEN'::text, 'DELETED'::text, 'UNAVAILABLE'::text])))
);


ALTER TABLE public.marketing_comments OWNER TO postgres;

--
-- Name: marketing_content_cards; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_content_cards (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    content_id uuid NOT NULL,
    "position" integer NOT NULL,
    text text NOT NULL,
    visual_brief text NOT NULL,
    asset_id uuid,
    status text DEFAULT 'PENDING'::text NOT NULL,
    generation_error text,
    revision integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT marketing_content_cards_position_check CHECK ((("position" >= 1) AND ("position" <= 10))),
    CONSTRAINT marketing_content_cards_revision_check CHECK ((revision > 0)),
    CONSTRAINT marketing_content_cards_status_check CHECK ((status = ANY (ARRAY['PENDING'::text, 'GENERATING'::text, 'READY'::text, 'FAILED'::text])))
);


ALTER TABLE public.marketing_content_cards OWNER TO postgres;

--
-- Name: marketing_content_radar; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_content_radar (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    research_key text NOT NULL,
    topic text NOT NULL,
    source_url text NOT NULL,
    source_name text NOT NULL,
    source_published_at timestamp with time zone,
    summary text NOT NULL,
    relevance text NOT NULL,
    researched_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.marketing_content_radar OWNER TO postgres;

--
-- Name: marketing_content_versions; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_content_versions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    content_id uuid NOT NULL,
    revision integer NOT NULL,
    change_type text NOT NULL,
    snapshot jsonb NOT NULL,
    actor_email text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.marketing_content_versions OWNER TO postgres;

--
-- Name: marketing_edit_history; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_edit_history (
    id bigint NOT NULL,
    content_id uuid NOT NULL,
    actor_email text NOT NULL,
    action text NOT NULL,
    previous_state jsonb,
    next_state jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.marketing_edit_history OWNER TO postgres;

--
-- Name: marketing_edit_history_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_edit_history ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.marketing_edit_history_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: marketing_engagement_suggestions; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_engagement_suggestions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    suggestion_date date NOT NULL,
    slot smallint NOT NULL,
    category text NOT NULL,
    source_url text,
    source_account text,
    topic text,
    suggested_comment text,
    rationale text,
    status text DEFAULT 'PENDING_RESEARCH'::text NOT NULL,
    approved_at timestamp with time zone,
    approved_by text,
    posted_at timestamp with time zone,
    updated_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT marketing_engagement_suggestions_category_check CHECK ((category = ANY (ARRAY['MEDICAMENTOS_EMAGRECIMENTO'::text, 'INFLUENCIADORES_ALIMENTACAO'::text, 'ALIMENTACAO_E_SAUDE'::text, 'FITNESS_BRASILIA_REGIAO'::text, 'EMAGRECIMENTO_E_MUSCULACAO'::text]))),
    CONSTRAINT marketing_engagement_suggestions_slot_check CHECK (((slot >= 1) AND (slot <= 5))),
    CONSTRAINT marketing_engagement_suggestions_status_check CHECK ((status = ANY (ARRAY['PENDING_RESEARCH'::text, 'PENDING_APPROVAL'::text, 'APPROVED'::text, 'POSTED'::text, 'SKIPPED'::text])))
);


ALTER TABLE public.marketing_engagement_suggestions OWNER TO postgres;

--
-- Name: marketing_generation_batches; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_generation_batches (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    week_start date NOT NULL,
    requested_count integer DEFAULT 4 NOT NULL,
    ready_count integer DEFAULT 0 NOT NULL,
    status text DEFAULT 'GENERATING'::text NOT NULL,
    trigger_type text NOT NULL,
    idempotency_key text NOT NULL,
    model text,
    prompt_version text,
    requested_by text NOT NULL,
    error_message text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    completed_at timestamp with time zone,
    CONSTRAINT marketing_generation_batches_ready_count_check CHECK ((ready_count >= 0)),
    CONSTRAINT marketing_generation_batches_requested_count_check CHECK (((requested_count >= 3) AND (requested_count <= 4))),
    CONSTRAINT marketing_generation_batches_status_check CHECK ((status = ANY (ARRAY['GENERATING'::text, 'READY'::text, 'PARTIAL'::text, 'FAILED'::text]))),
    CONSTRAINT marketing_generation_batches_trigger_type_check CHECK ((trigger_type = ANY (ARRAY['MANUAL'::text, 'WEEKLY_CRON'::text])))
);


ALTER TABLE public.marketing_generation_batches OWNER TO postgres;

--
-- Name: marketing_generation_jobs; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_generation_jobs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    batch_id uuid NOT NULL,
    content_id uuid NOT NULL,
    card_id uuid,
    job_type text NOT NULL,
    status text DEFAULT 'QUEUED'::text NOT NULL,
    idempotency_key text NOT NULL,
    attempts integer DEFAULT 0 NOT NULL,
    max_attempts integer DEFAULT 2 NOT NULL,
    input_snapshot jsonb DEFAULT '{}'::jsonb NOT NULL,
    provider_request_id text,
    error_code text,
    error_message text,
    available_at timestamp with time zone DEFAULT now() NOT NULL,
    started_at timestamp with time zone,
    completed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT marketing_generation_jobs_job_type_check CHECK ((job_type = ANY (ARRAY['IMAGE'::text, 'CAPTION'::text, 'CARD'::text, 'PROPOSAL'::text]))),
    CONSTRAINT marketing_generation_jobs_status_check CHECK ((status = ANY (ARRAY['QUEUED'::text, 'PROCESSING'::text, 'SUCCEEDED'::text, 'FAILED'::text, 'REVIEW_REQUIRED'::text])))
);


ALTER TABLE public.marketing_generation_jobs OWNER TO postgres;

--
-- Name: marketing_instagram_accounts; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_instagram_accounts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    instagram_user_id text,
    username text,
    account_name text,
    profile_picture_url text,
    followers_count integer,
    media_count integer,
    connection_status text DEFAULT 'PENDING'::text NOT NULL,
    scopes text[] DEFAULT '{}'::text[] NOT NULL,
    last_synced_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    facebook_page_id text,
    account_type text,
    token_expires_at timestamp with time zone,
    last_error text,
    CONSTRAINT marketing_instagram_accounts_connection_status_check CHECK ((connection_status = ANY (ARRAY['PENDING'::text, 'CONNECTED'::text, 'EXPIRED'::text, 'ERROR'::text])))
);


ALTER TABLE public.marketing_instagram_accounts OWNER TO postgres;

--
-- Name: marketing_instagram_credentials; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_instagram_credentials (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    account_id uuid NOT NULL,
    encrypted_access_token text NOT NULL,
    encryption_iv text NOT NULL,
    encryption_version smallint DEFAULT 1 NOT NULL,
    token_expires_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    encrypted_user_access_token text,
    user_encryption_iv text,
    auth_flow text DEFAULT 'FACEBOOK_LOGIN'::text NOT NULL,
    granted_scopes text[] DEFAULT '{}'::text[] NOT NULL,
    page_tasks text[] DEFAULT '{}'::text[] NOT NULL,
    refresh_after timestamp with time zone,
    last_validated_at timestamp with time zone,
    last_refreshed_at timestamp with time zone,
    CONSTRAINT marketing_instagram_credentials_auth_flow_check CHECK ((auth_flow = 'FACEBOOK_LOGIN'::text))
);


ALTER TABLE public.marketing_instagram_credentials OWNER TO postgres;

--
-- Name: marketing_instagram_posts; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_instagram_posts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    account_id uuid,
    content_id uuid,
    instagram_media_id text NOT NULL,
    permalink text,
    media_type text,
    caption text,
    posted_at timestamp with time zone,
    raw_snapshot jsonb DEFAULT '{}'::jsonb NOT NULL,
    synced_at timestamp with time zone DEFAULT now() NOT NULL,
    media_url text,
    thumbnail_url text,
    status text DEFAULT 'IMPORTED'::text NOT NULL,
    origin text DEFAULT 'instagram'::text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT marketing_instagram_posts_origin_check CHECK ((origin = 'instagram'::text)),
    CONSTRAINT marketing_instagram_posts_status_check CHECK ((status = ANY (ARRAY['IMPORTED'::text, 'AVAILABLE'::text, 'UNAVAILABLE'::text, 'ARCHIVED'::text])))
);


ALTER TABLE public.marketing_instagram_posts OWNER TO postgres;

--
-- Name: marketing_metrics; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_metrics (
    id bigint NOT NULL,
    instagram_media_id text,
    metric_name text NOT NULL,
    metric_value numeric,
    metric_period text,
    captured_at timestamp with time zone DEFAULT now() NOT NULL,
    account_id uuid,
    source text DEFAULT 'instagram'::text NOT NULL,
    raw_snapshot jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT marketing_metrics_subject_check CHECK (((account_id IS NOT NULL) OR (instagram_media_id IS NOT NULL)))
);


ALTER TABLE public.marketing_metrics OWNER TO postgres;

--
-- Name: marketing_metrics_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_metrics ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.marketing_metrics_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: marketing_oauth_states; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_oauth_states (
    state_hash text NOT NULL,
    actor_email text NOT NULL,
    redirect_to text NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    consumed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.marketing_oauth_states OWNER TO postgres;

--
-- Name: marketing_product_assets; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_product_assets (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    product_key text NOT NULL,
    display_name text NOT NULL,
    source_filename text NOT NULL,
    storage_path text NOT NULL,
    sha256 text NOT NULL,
    mime_type text DEFAULT 'image/jpeg'::text NOT NULL,
    width integer NOT NULL,
    height integer NOT NULL,
    asset_kind text NOT NULL,
    verification_status text DEFAULT 'PENDING'::text NOT NULL,
    rights_note text,
    product_note text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT marketing_product_assets_asset_kind_check CHECK ((asset_kind = ANY (ARRAY['PRODUCT_PHOTO'::text, 'CAMPAIGN_REFERENCE'::text]))),
    CONSTRAINT marketing_product_assets_verification_status_check CHECK ((verification_status = ANY (ARRAY['PENDING'::text, 'VERIFIED'::text, 'RESTRICTED'::text])))
);


ALTER TABLE public.marketing_product_assets OWNER TO postgres;

--
-- Name: marketing_publish_attempts; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_publish_attempts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    content_id uuid NOT NULL,
    trigger_type text NOT NULL,
    status text DEFAULT 'PROCESSING'::text NOT NULL,
    creation_id text,
    instagram_media_id text,
    permalink text,
    error_code text,
    error_message text,
    started_at timestamp with time zone DEFAULT now() NOT NULL,
    completed_at timestamp with time zone,
    content_revision integer DEFAULT 1 NOT NULL,
    idempotency_key text,
    container_status text,
    response_snapshot jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT marketing_publish_attempts_status_check CHECK ((status = ANY (ARRAY['PROCESSING'::text, 'SUCCEEDED'::text, 'REVIEW_REQUIRED'::text]))),
    CONSTRAINT marketing_publish_attempts_trigger_type_check CHECK ((trigger_type = ANY (ARRAY['MANUAL'::text, 'SCHEDULED'::text])))
);


ALTER TABLE public.marketing_publish_attempts OWNER TO postgres;

--
-- Name: marketing_radar_runs; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_radar_runs (
    research_key text NOT NULL,
    status text NOT NULL,
    source_count integer DEFAULT 0 NOT NULL,
    error_message text,
    researched_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT marketing_radar_runs_status_check CHECK ((status = ANY (ARRAY['COMPLETE'::text, 'PARTIAL'::text, 'FAILED'::text])))
);


ALTER TABLE public.marketing_radar_runs OWNER TO postgres;

--
-- Name: marketing_suggested_replies; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_suggested_replies (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    comment_id uuid NOT NULL,
    suggestion text NOT NULL,
    status text DEFAULT 'DRAFT'::text NOT NULL,
    approved_by text,
    approved_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT marketing_suggested_replies_check CHECK (((status <> 'APPROVED'::text) OR ((approved_by IS NOT NULL) AND (approved_at IS NOT NULL)))),
    CONSTRAINT marketing_suggested_replies_status_check CHECK ((status = ANY (ARRAY['DRAFT'::text, 'PENDING_APPROVAL'::text, 'APPROVED'::text, 'REJECTED'::text])))
);


ALTER TABLE public.marketing_suggested_replies OWNER TO postgres;

--
-- Name: marketing_sync_runs; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_sync_runs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    account_id uuid,
    trigger_type text DEFAULT 'MANUAL'::text NOT NULL,
    status text DEFAULT 'RUNNING'::text NOT NULL,
    started_by text,
    started_at timestamp with time zone DEFAULT now() NOT NULL,
    finished_at timestamp with time zone,
    posts_found integer DEFAULT 0 NOT NULL,
    posts_created integer DEFAULT 0 NOT NULL,
    posts_updated integer DEFAULT 0 NOT NULL,
    metrics_collected integer DEFAULT 0 NOT NULL,
    comments_imported integer DEFAULT 0 NOT NULL,
    error_count integer DEFAULT 0 NOT NULL,
    errors jsonb DEFAULT '[]'::jsonb NOT NULL,
    result jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT marketing_sync_runs_comments_imported_check CHECK ((comments_imported >= 0)),
    CONSTRAINT marketing_sync_runs_error_count_check CHECK ((error_count >= 0)),
    CONSTRAINT marketing_sync_runs_metrics_collected_check CHECK ((metrics_collected >= 0)),
    CONSTRAINT marketing_sync_runs_posts_created_check CHECK ((posts_created >= 0)),
    CONSTRAINT marketing_sync_runs_posts_found_check CHECK ((posts_found >= 0)),
    CONSTRAINT marketing_sync_runs_posts_updated_check CHECK ((posts_updated >= 0)),
    CONSTRAINT marketing_sync_runs_status_check CHECK ((status = ANY (ARRAY['RUNNING'::text, 'SUCCEEDED'::text, 'PARTIAL'::text, 'FAILED'::text]))),
    CONSTRAINT marketing_sync_runs_trigger_type_check CHECK ((trigger_type = ANY (ARRAY['MANUAL'::text, 'SCHEDULED'::text])))
);


ALTER TABLE public.marketing_sync_runs OWNER TO postgres;

--
-- Name: marketing_user_roles; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.marketing_user_roles (
    email text NOT NULL,
    display_name text DEFAULT ''::text NOT NULL,
    role text NOT NULL,
    active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT marketing_user_roles_role_check CHECK ((role = ANY (ARRAY['admin'::text, 'editor'::text, 'approver'::text, 'analyst'::text])))
);


ALTER TABLE public.marketing_user_roles OWNER TO postgres;

--
-- Name: meta_capi_entregas; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.meta_capi_entregas (
    id bigint NOT NULL,
    event_id uuid NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    tentativas integer DEFAULT 0 NOT NULL,
    http_status integer,
    meta_trace_id text,
    ultimo_erro text,
    resposta_resumo jsonb DEFAULT '{}'::jsonb NOT NULL,
    enviado_em timestamp with time zone,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT meta_capi_entregas_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'processing'::text, 'sent'::text, 'waiting_configuration'::text, 'skipped_no_consent'::text, 'error'::text]))),
    CONSTRAINT meta_capi_entregas_tentativas_check CHECK ((tentativas >= 0)),
    CONSTRAINT meta_capi_resposta_objeto_check CHECK ((jsonb_typeof(resposta_resumo) = 'object'::text))
);


ALTER TABLE public.meta_capi_entregas OWNER TO postgres;

--
-- Name: meta_capi_entregas_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.meta_capi_entregas ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.meta_capi_entregas_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: native_push_tokens; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.native_push_tokens (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    token text NOT NULL,
    plataforma text NOT NULL,
    device_info text,
    ativo boolean DEFAULT true NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT native_push_tokens_plataforma_check CHECK ((plataforma = ANY (ARRAY['android'::text, 'ios'::text]))),
    CONSTRAINT native_push_tokens_token_check CHECK (((char_length(token) >= 20) AND (char_length(token) <= 4096)))
);


ALTER TABLE public.native_push_tokens OWNER TO postgres;

--
-- Name: notification_deliveries; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.notification_deliveries (
    id bigint NOT NULL,
    schedule_id uuid,
    executada_em timestamp with time zone DEFAULT now() NOT NULL,
    usuarios_inbox integer DEFAULT 0 NOT NULL,
    push_enviados integer DEFAULT 0 NOT NULL,
    push_falhos integer DEFAULT 0 NOT NULL,
    detalhes jsonb DEFAULT '{}'::jsonb NOT NULL,
    fcm_enviados integer DEFAULT 0 NOT NULL,
    fcm_falhos integer DEFAULT 0 NOT NULL,
    pedido_id bigint
);


ALTER TABLE public.notification_deliveries OWNER TO postgres;

--
-- Name: notification_deliveries_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.notification_deliveries ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.notification_deliveries_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: notification_inbox; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.notification_inbox (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    schedule_id uuid,
    user_id uuid NOT NULL,
    titulo text NOT NULL,
    mensagem text NOT NULL,
    referencia_data date NOT NULL,
    lida_em timestamp with time zone,
    criada_em timestamp with time zone DEFAULT now() NOT NULL,
    pedido_id bigint,
    url text DEFAULT '/'::text NOT NULL
);


ALTER TABLE public.notification_inbox OWNER TO postgres;

--
-- Name: notification_schedules; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.notification_schedules (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    titulo text DEFAULT 'Viva Leve'::text NOT NULL,
    mensagem text NOT NULL,
    tipo text NOT NULL,
    dia_semana smallint,
    hora time without time zone,
    agendada_para timestamp with time zone,
    ativa boolean DEFAULT true NOT NULL,
    ultima_execucao_em timestamp with time zone,
    criado_por uuid DEFAULT auth.uid(),
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT notification_schedule_campos_check CHECK ((((tipo = 'semanal'::text) AND (dia_semana IS NOT NULL) AND (hora IS NOT NULL) AND (agendada_para IS NULL)) OR ((tipo = 'unica'::text) AND (agendada_para IS NOT NULL) AND (dia_semana IS NULL) AND (hora IS NULL)))),
    CONSTRAINT notification_schedules_dia_semana_check CHECK (((dia_semana >= 0) AND (dia_semana <= 6))),
    CONSTRAINT notification_schedules_mensagem_check CHECK (((char_length(mensagem) >= 3) AND (char_length(mensagem) <= 500))),
    CONSTRAINT notification_schedules_tipo_check CHECK ((tipo = ANY (ARRAY['semanal'::text, 'unica'::text]))),
    CONSTRAINT notification_schedules_titulo_check CHECK (((char_length(titulo) >= 1) AND (char_length(titulo) <= 80)))
);


ALTER TABLE public.notification_schedules OWNER TO postgres;

--
-- Name: pedidos_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.pedidos ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.pedidos_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: perfis; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.perfis (
    id uuid NOT NULL,
    nome text,
    telefone text,
    criado_em timestamp with time zone DEFAULT timezone('utc'::text, now()),
    meta_calorias integer DEFAULT 2000 NOT NULL
);


ALTER TABLE public.perfis OWNER TO postgres;

--
-- Name: perfis_clientes; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.perfis_clientes (
    id uuid NOT NULL,
    nome_completo text NOT NULL,
    telefone text,
    endereco_rua text,
    endereco_numero text,
    endereco_complemento text,
    bairro text,
    regiao_df text,
    criado_em timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    sexo text,
    peso_kg numeric,
    altura_cm numeric,
    idade integer,
    nivel_atividade text DEFAULT 'sedentario'::text NOT NULL,
    endereco_uf text,
    fiscal_cpf_cnpj text,
    fiscal_inscricao_estadual text,
    fiscal_indicador_ie text,
    fiscal_cep text,
    fiscal_codigo_municipio_ibge text,
    CONSTRAINT perfis_clientes_endereco_uf_check CHECK (((endereco_uf IS NULL) OR (endereco_uf ~ '^[A-Z]{2}$'::text))),
    CONSTRAINT perfis_clientes_fiscal_cep_check CHECK (((fiscal_cep IS NULL) OR (fiscal_cep ~ '^[0-9]{8}$'::text))),
    CONSTRAINT perfis_clientes_fiscal_cpf_cnpj_check CHECK (((fiscal_cpf_cnpj IS NULL) OR (fiscal_cpf_cnpj ~ '^[0-9]{11}([0-9]{3})?$'::text))),
    CONSTRAINT perfis_clientes_fiscal_ibge_check CHECK (((fiscal_codigo_municipio_ibge IS NULL) OR (fiscal_codigo_municipio_ibge ~ '^[0-9]{7}$'::text))),
    CONSTRAINT perfis_clientes_fiscal_indicador_ie_check CHECK (((fiscal_indicador_ie IS NULL) OR (fiscal_indicador_ie = ANY (ARRAY['1'::text, '2'::text, '9'::text]))))
);


ALTER TABLE public.perfis_clientes OWNER TO postgres;

--
-- Name: plano_nutri_ai_usage; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.plano_nutri_ai_usage (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    requisicao_id uuid NOT NULL,
    user_id uuid NOT NULL,
    idempotency_key text NOT NULL,
    week_start date NOT NULL,
    model text NOT NULL,
    status text NOT NULL,
    generation_source text NOT NULL,
    result text NOT NULL,
    fallback_reason text,
    input_tokens bigint DEFAULT 0 NOT NULL,
    cached_input_tokens bigint DEFAULT 0 NOT NULL,
    output_tokens bigint DEFAULT 0 NOT NULL,
    reserved_cost_usd numeric(12,8) DEFAULT 0 NOT NULL,
    estimated_cost_usd numeric(12,8) DEFAULT 0 NOT NULL,
    provider_request_id text,
    response_snapshot jsonb,
    called_at timestamp with time zone DEFAULT now() NOT NULL,
    finalized_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT plano_nutri_ai_usage_cached_input_tokens_check CHECK ((cached_input_tokens >= 0)),
    CONSTRAINT plano_nutri_ai_usage_estimated_cost_usd_check CHECK ((estimated_cost_usd >= (0)::numeric)),
    CONSTRAINT plano_nutri_ai_usage_generation_source_check CHECK ((generation_source = ANY (ARRAY['AI'::text, 'FALLBACK'::text]))),
    CONSTRAINT plano_nutri_ai_usage_input_tokens_check CHECK ((input_tokens >= 0)),
    CONSTRAINT plano_nutri_ai_usage_output_tokens_check CHECK ((output_tokens >= 0)),
    CONSTRAINT plano_nutri_ai_usage_reserved_cost_usd_check CHECK ((reserved_cost_usd >= (0)::numeric)),
    CONSTRAINT plano_nutri_ai_usage_status_check CHECK ((status = ANY (ARRAY['RESERVED'::text, 'AI_SUCCESS'::text, 'FALLBACK'::text])))
);


ALTER TABLE public.plano_nutri_ai_usage OWNER TO postgres;

--
-- Name: planos_gerados; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.planos_gerados (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    requisicao_id uuid NOT NULL,
    data_plano date DEFAULT CURRENT_DATE NOT NULL,
    objetivo_estabelecido text NOT NULL,
    kcal_diaria_meta numeric DEFAULT 2000 NOT NULL,
    plano_semanal jsonb DEFAULT '[]'::jsonb NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.planos_gerados OWNER TO postgres;

--
-- Name: planos_marmitas; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.planos_marmitas (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    pedido_id bigint NOT NULL,
    produto_id bigint NOT NULL,
    cliente_id uuid NOT NULL,
    nome text NOT NULL,
    configuracao jsonb NOT NULL,
    sabores jsonb NOT NULL,
    total_marmitas integer NOT NULL,
    dia_semana integer NOT NULL,
    status text DEFAULT 'Aguardando pagamento'::text NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT planos_marmitas_dia_semana_check CHECK (((dia_semana >= 1) AND (dia_semana <= 6))),
    CONSTRAINT planos_marmitas_status_check CHECK ((status = ANY (ARRAY['Aguardando pagamento'::text, 'Ativo'::text, 'Suspenso'::text, 'Concluído'::text, 'Cancelado'::text]))),
    CONSTRAINT planos_marmitas_total_marmitas_check CHECK ((total_marmitas > 0))
);


ALTER TABLE public.planos_marmitas OWNER TO postgres;

--
-- Name: planos_marmitas_historico; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.planos_marmitas_historico (
    id bigint NOT NULL,
    plano_id uuid NOT NULL,
    pedido_entrega_id bigint,
    evento text NOT NULL,
    detalhes jsonb DEFAULT '{}'::jsonb NOT NULL,
    ator_id uuid,
    criado_em timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.planos_marmitas_historico OWNER TO postgres;

--
-- Name: planos_marmitas_historico_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.planos_marmitas_historico ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.planos_marmitas_historico_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: planos_marmitas_resumo; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.planos_marmitas_resumo WITH (security_invoker='true') AS
 SELECT p.id,
    p.pedido_id,
    p.produto_id,
    p.cliente_id,
    p.nome,
    p.configuracao,
    p.sabores,
    p.total_marmitas,
    p.dia_semana,
    p.status,
    p.criado_em,
    (COALESCE(d.entregues, (0)::numeric))::integer AS entregues,
    (((p.total_marmitas)::numeric - COALESCE(d.entregues, (0)::numeric)))::integer AS saldo,
    d.proxima_entrega,
    r.pagamento_status,
    r.meio_pagamento,
    r.voucher_bandeira,
    r.valor_total,
    r.pago_em,
    r.endereco_entrega,
    COALESCE(c.nome_completo, f.nome, 'Cliente'::text) AS cliente_nome
   FROM ((((public.planos_marmitas p
     JOIN public.pedidos r ON ((r.id = p.pedido_id)))
     LEFT JOIN public.perfis_clientes c ON ((c.id = p.cliente_id)))
     LEFT JOIN public.perfis f ON ((f.id = p.cliente_id)))
     LEFT JOIN LATERAL ( SELECT sum(
                CASE
                    WHEN (pedidos.status = 'Entregue'::text) THEN ( SELECT sum(((i.value ->> 'quantidade'::text))::integer) AS sum
                       FROM jsonb_array_elements(pedidos.itens) i(value))
                    ELSE (0)::bigint
                END) AS entregues,
            min(pedidos.entrega_prevista) FILTER (WHERE (pedidos.status <> ALL (ARRAY['Entregue'::text, 'Cancelado'::text]))) AS proxima_entrega
           FROM public.pedidos
          WHERE (pedidos.plano_id = p.id)) d ON (true));


ALTER VIEW public.planos_marmitas_resumo OWNER TO postgres;

--
-- Name: planos_requisicoes; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.planos_requisicoes (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    objetivo text NOT NULL,
    receita_url text,
    preferencias jsonb DEFAULT '{}'::jsonb NOT NULL,
    padrao_refeicoes jsonb DEFAULT '{}'::jsonb NOT NULL,
    status text DEFAULT 'pendente'::text NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT planos_requisicoes_objetivo_check CHECK ((objetivo = ANY (ARRAY['Perda de Peso'::text, 'Manutencao'::text, 'Ganho de Massa'::text]))),
    CONSTRAINT planos_requisicoes_status_check CHECK ((status = ANY (ARRAY['pendente'::text, 'em_revisao'::text, 'concluido'::text, 'erro'::text])))
);


ALTER TABLE public.planos_requisicoes OWNER TO postgres;

--
-- Name: premium_audit; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.premium_audit (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    actor_id uuid,
    agent text DEFAULT 'server'::text NOT NULL,
    action text NOT NULL,
    entity text NOT NULL,
    entity_id text NOT NULL,
    before_state jsonb,
    after_state jsonb,
    origin text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.premium_audit OWNER TO postgres;

--
-- Name: premium_checkouts; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.premium_checkouts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    plan_id uuid NOT NULL,
    plan_snapshot jsonb NOT NULL,
    amount_cents integer NOT NULL,
    duration_days integer NOT NULL,
    gateway text NOT NULL,
    gateway_preference_id text,
    gateway_payment_id text,
    status text DEFAULT 'CREATED'::text NOT NULL,
    idempotency_key uuid NOT NULL,
    status_detail text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    paid_at timestamp with time zone,
    CONSTRAINT premium_checkouts_amount_cents_check CHECK ((amount_cents >= 0)),
    CONSTRAINT premium_checkouts_duration_days_check CHECK (((duration_days >= 1) AND (duration_days <= 3660))),
    CONSTRAINT premium_checkouts_status_check CHECK ((status = ANY (ARRAY['CREATED'::text, 'PENDING'::text, 'PROCESSING'::text, 'APPROVED'::text, 'DECLINED'::text, 'CANCELLED'::text, 'REFUNDED'::text, 'CHARGEBACK'::text, 'ERROR'::text])))
);


ALTER TABLE public.premium_checkouts OWNER TO postgres;

--
-- Name: premium_email_outbox; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.premium_email_outbox (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    template_code text NOT NULL,
    recipient_email text NOT NULL,
    partner_id uuid,
    pending_benefit_id uuid,
    variables jsonb DEFAULT '{}'::jsonb NOT NULL,
    status text DEFAULT 'PENDING'::text NOT NULL,
    attempts integer DEFAULT 0 NOT NULL,
    provider_message_id text,
    last_error text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    sent_at timestamp with time zone,
    CONSTRAINT premium_email_outbox_status_check CHECK ((status = ANY (ARRAY['PENDING'::text, 'SENDING'::text, 'SENT'::text, 'FAILED'::text])))
);


ALTER TABLE public.premium_email_outbox OWNER TO postgres;

--
-- Name: premium_email_templates; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.premium_email_templates (
    code text NOT NULL,
    subject_template text NOT NULL,
    html_template text NOT NULL,
    active boolean DEFAULT true NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.premium_email_templates OWNER TO postgres;

--
-- Name: premium_grants; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.premium_grants (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    plan_id uuid NOT NULL,
    plan_snapshot jsonb NOT NULL,
    duration_days integer NOT NULL,
    source_type text NOT NULL,
    source_id text NOT NULL,
    idempotency_key text NOT NULL,
    partner_id uuid,
    start_at timestamp with time zone NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    status text DEFAULT 'ACTIVE'::text NOT NULL,
    actor_id uuid,
    reason text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT premium_grants_check CHECK ((expires_at > start_at)),
    CONSTRAINT premium_grants_check1 CHECK (((source_type = ANY (ARRAY['PARTNER'::text, 'VIP_GROUP'::text])) = (partner_id IS NOT NULL))),
    CONSTRAINT premium_grants_duration_days_check CHECK (((duration_days >= 1) AND (duration_days <= 3660))),
    CONSTRAINT premium_grants_idempotency_key_check CHECK (((length(TRIM(BOTH FROM idempotency_key)) >= 1) AND (length(TRIM(BOTH FROM idempotency_key)) <= 250))),
    CONSTRAINT premium_grants_reason_check CHECK (((length(TRIM(BOTH FROM reason)) >= 1) AND (length(TRIM(BOTH FROM reason)) <= 1000))),
    CONSTRAINT premium_grants_source_id_check CHECK (((length(TRIM(BOTH FROM source_id)) >= 1) AND (length(TRIM(BOTH FROM source_id)) <= 200))),
    CONSTRAINT premium_grants_source_type_check CHECK ((source_type = ANY (ARRAY['SUBSCRIPTION'::text, 'PURCHASE_REWARD'::text, 'PARTNER'::text, 'VIP_GROUP'::text, 'ADMIN'::text, 'PROMOTION'::text]))),
    CONSTRAINT premium_grants_status_check CHECK ((status = ANY (ARRAY['ACTIVE'::text, 'EXPIRED'::text, 'CANCELLED'::text, 'REVIEW_REQUIRED'::text])))
);


ALTER TABLE public.premium_grants OWNER TO postgres;

--
-- Name: premium_import_batches; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.premium_import_batches (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    partner_id uuid NOT NULL,
    reference text NOT NULL,
    created_by uuid NOT NULL,
    plan_id uuid NOT NULL,
    duration_days integer NOT NULL,
    start_policy text DEFAULT 'CONFIRMATION'::text NOT NULL,
    total_rows integer DEFAULT 0 NOT NULL,
    valid_rows integer DEFAULT 0 NOT NULL,
    invalid_rows integer DEFAULT 0 NOT NULL,
    duplicated_rows integer DEFAULT 0 NOT NULL,
    activated_rows integer DEFAULT 0 NOT NULL,
    pending_rows integer DEFAULT 0 NOT NULL,
    status text DEFAULT 'PREVIEW'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    confirmed_at timestamp with time zone,
    CONSTRAINT premium_import_batches_duration_days_check CHECK (((duration_days >= 1) AND (duration_days <= 3660))),
    CONSTRAINT premium_import_batches_status_check CHECK ((status = ANY (ARRAY['PREVIEW'::text, 'CONFIRMED'::text, 'PARTIAL'::text, 'FAILED'::text])))
);


ALTER TABLE public.premium_import_batches OWNER TO postgres;

--
-- Name: premium_import_rows; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.premium_import_rows (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    batch_id uuid NOT NULL,
    row_number integer NOT NULL,
    name text DEFAULT ''::text NOT NULL,
    email text DEFAULT ''::text NOT NULL,
    normalized_email text DEFAULT ''::text NOT NULL,
    status text NOT NULL,
    error_message text,
    user_id uuid,
    grant_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT premium_import_rows_status_check CHECK ((status = ANY (ARRAY['INVALID'::text, 'DUPLICATE'::text, 'EXISTING_USER'::text, 'PENDING_USER'::text, 'ALREADY_ACTIVE'::text, 'ACTIVATED'::text, 'PENDING_REGISTRATION'::text, 'ERROR'::text])))
);


ALTER TABLE public.premium_import_rows OWNER TO postgres;

--
-- Name: premium_partners; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.premium_partners (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    logo_url text,
    description text DEFAULT ''::text NOT NULL,
    responsible_name text DEFAULT ''::text NOT NULL,
    email text,
    phone text,
    partner_type text DEFAULT 'OTHER'::text NOT NULL,
    partnership_type text DEFAULT 'PERMUTA / DIVULGAÇÃO'::text NOT NULL,
    plan_id uuid NOT NULL,
    duration_days integer NOT NULL,
    active boolean DEFAULT true NOT NULL,
    start_at timestamp with time zone DEFAULT now() NOT NULL,
    end_at timestamp with time zone,
    notes text DEFAULT ''::text NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT premium_partners_check CHECK (((end_at IS NULL) OR (end_at > start_at))),
    CONSTRAINT premium_partners_duration_days_check CHECK (((duration_days >= 1) AND (duration_days <= 3660))),
    CONSTRAINT premium_partners_name_check CHECK (((length(TRIM(BOTH FROM name)) >= 1) AND (length(TRIM(BOTH FROM name)) <= 160)))
);


ALTER TABLE public.premium_partners OWNER TO postgres;

--
-- Name: premium_payment_events; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.premium_payment_events (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    checkout_id uuid NOT NULL,
    gateway text NOT NULL,
    gateway_event_id text NOT NULL,
    status text NOT NULL,
    amount_cents integer,
    payload_digest text,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    processed_at timestamp with time zone,
    error text
);


ALTER TABLE public.premium_payment_events OWNER TO postgres;

--
-- Name: premium_pending_benefits; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.premium_pending_benefits (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    email text NOT NULL,
    normalized_email text NOT NULL,
    name text DEFAULT ''::text NOT NULL,
    partner_id uuid NOT NULL,
    plan_id uuid NOT NULL,
    duration_days integer NOT NULL,
    import_batch_id uuid NOT NULL,
    import_row_id uuid NOT NULL,
    status text DEFAULT 'PENDING_REGISTRATION'::text NOT NULL,
    expiration_policy text DEFAULT 'ON_REGISTRATION'::text NOT NULL,
    expires_at timestamp with time zone,
    user_id uuid,
    grant_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    activated_at timestamp with time zone,
    CONSTRAINT premium_pending_benefits_duration_days_check CHECK (((duration_days >= 1) AND (duration_days <= 3660))),
    CONSTRAINT premium_pending_benefits_status_check CHECK ((status = ANY (ARRAY['PENDING_REGISTRATION'::text, 'ACTIVATED'::text, 'EXPIRED'::text, 'CANCELLED'::text, 'ERROR'::text])))
);


ALTER TABLE public.premium_pending_benefits OWNER TO postgres;

--
-- Name: premium_plans; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.premium_plans (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    description text DEFAULT ''::text NOT NULL,
    price_cents integer NOT NULL,
    duration_days integer NOT NULL,
    resources text[] NOT NULL,
    active boolean DEFAULT true NOT NULL,
    highlighted boolean DEFAULT false NOT NULL,
    display_order integer DEFAULT 0 NOT NULL,
    promotional_text text DEFAULT ''::text NOT NULL,
    renewable boolean DEFAULT true NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT premium_plans_code_check CHECK ((code ~ '^[a-z][a-z0-9_]{1,49}$'::text)),
    CONSTRAINT premium_plans_duration_days_check CHECK (((duration_days >= 1) AND (duration_days <= 3660))),
    CONSTRAINT premium_plans_name_check CHECK (((length(TRIM(BOTH FROM name)) >= 1) AND (length(TRIM(BOTH FROM name)) <= 120))),
    CONSTRAINT premium_plans_price_cents_check CHECK ((price_cents >= 0)),
    CONSTRAINT premium_plans_resources_check CHECK ((cardinality(resources) > 0))
);


ALTER TABLE public.premium_plans OWNER TO postgres;

--
-- Name: premium_resource_periods; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.premium_resource_periods (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    grant_id uuid NOT NULL,
    user_id uuid NOT NULL,
    resource text NOT NULL,
    start_at timestamp with time zone NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    CONSTRAINT premium_resource_periods_check CHECK ((expires_at > start_at))
);


ALTER TABLE public.premium_resource_periods OWNER TO postgres;

--
-- Name: premium_settings; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.premium_settings (
    id boolean DEFAULT true NOT NULL,
    commercial_enabled boolean DEFAULT false NOT NULL,
    enforcement_enabled boolean DEFAULT false NOT NULL,
    purchase_reward_enabled boolean DEFAULT false NOT NULL,
    purchase_minimum_cents integer DEFAULT 15000 NOT NULL,
    purchase_plan_id uuid NOT NULL,
    purchase_duration_days integer DEFAULT 30 NOT NULL,
    expiry_alert_days integer DEFAULT 5 NOT NULL,
    accumulation_policy text DEFAULT 'EXTEND'::text NOT NULL,
    pending_activation_policy text DEFAULT 'AUTOMATIC'::text NOT NULL,
    pending_validity_days integer,
    version integer DEFAULT 1 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    purchase_include_shipping boolean DEFAULT false NOT NULL,
    transition_enabled boolean DEFAULT false NOT NULL,
    transition_duration_days integer DEFAULT 30 NOT NULL,
    transition_plan_id uuid,
    transition_starts_at timestamp with time zone,
    CONSTRAINT premium_settings_accumulation_policy_check CHECK ((accumulation_policy = ANY (ARRAY['EXTEND'::text, 'KEEP_ACTIVE'::text]))),
    CONSTRAINT premium_settings_expiry_alert_days_check CHECK (((expiry_alert_days >= 0) AND (expiry_alert_days <= 365))),
    CONSTRAINT premium_settings_id_check CHECK (id),
    CONSTRAINT premium_settings_pending_activation_policy_check CHECK ((pending_activation_policy = ANY (ARRAY['AUTOMATIC'::text, 'MANUAL'::text]))),
    CONSTRAINT premium_settings_pending_validity_days_check CHECK (((pending_validity_days >= 1) AND (pending_validity_days <= 3660))),
    CONSTRAINT premium_settings_purchase_duration_days_check CHECK (((purchase_duration_days >= 1) AND (purchase_duration_days <= 3660))),
    CONSTRAINT premium_settings_purchase_minimum_cents_check CHECK ((purchase_minimum_cents > 0)),
    CONSTRAINT premium_settings_transition_duration_days_check CHECK (((transition_duration_days >= 1) AND (transition_duration_days <= 3660))),
    CONSTRAINT premium_transition_plan_required CHECK (((NOT transition_enabled) OR (transition_plan_id IS NOT NULL)))
);


ALTER TABLE public.premium_settings OWNER TO postgres;

--
-- Name: premium_usage_events; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.premium_usage_events (
    id bigint NOT NULL,
    user_id uuid,
    event_type text NOT NULL,
    resource text,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.premium_usage_events OWNER TO postgres;

--
-- Name: premium_usage_events_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.premium_usage_events ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.premium_usage_events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: produtos; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.produtos (
    id bigint NOT NULL,
    nome text NOT NULL,
    descricao text,
    preco numeric(10,2) NOT NULL,
    categoria public.departamento_produto NOT NULL,
    imagem_url text,
    estoque integer DEFAULT 0 NOT NULL,
    kcal integer DEFAULT 0,
    carboidratos numeric(5,1) DEFAULT 0.0,
    proteinas numeric(5,1) DEFAULT 0.0,
    gorduras numeric(5,1) DEFAULT 0.0,
    porcao_g integer DEFAULT 0,
    ativo boolean DEFAULT true NOT NULL,
    criado_em timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    created_at timestamp with time zone DEFAULT timezone('utc'::text, now()),
    tabela_nutri jsonb,
    tipo_produto text DEFAULT 'avulso'::text NOT NULL,
    disponivel_kit boolean DEFAULT false NOT NULL,
    plano_config jsonb,
    estoque_reservado integer DEFAULT 0 NOT NULL,
    estoque_disponivel integer GENERATED ALWAYS AS ((estoque - estoque_reservado)) STORED,
    imagem_thumbnail_url text,
    imagem_detalhe_url text,
    fiscal_ncm text,
    fiscal_cest text,
    fiscal_cfop text,
    fiscal_cst text,
    fiscal_csosn text,
    fiscal_origem text,
    fiscal_unidade text DEFAULT 'UN'::text NOT NULL,
    fiscal_gtin text,
    fiscal_aliquota_icms numeric(7,4),
    fiscal_dados_extras jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT produtos_estoque_reservado_check CHECK ((estoque_reservado >= 0)),
    CONSTRAINT produtos_fiscal_cest_check CHECK (((fiscal_cest IS NULL) OR (fiscal_cest ~ '^[0-9]{7}$'::text))),
    CONSTRAINT produtos_fiscal_cfop_check CHECK (((fiscal_cfop IS NULL) OR (fiscal_cfop ~ '^[0-9]{4}$'::text))),
    CONSTRAINT produtos_fiscal_extras_check CHECK ((jsonb_typeof(fiscal_dados_extras) = 'object'::text)),
    CONSTRAINT produtos_fiscal_gtin_check CHECK (((fiscal_gtin IS NULL) OR (fiscal_gtin ~ '^[0-9]{8,14}$'::text))),
    CONSTRAINT produtos_fiscal_ncm_check CHECK (((fiscal_ncm IS NULL) OR (fiscal_ncm ~ '^[0-9]{8}$'::text))),
    CONSTRAINT produtos_fiscal_unidade_check CHECK ((fiscal_unidade ~ '^[A-Z0-9]{1,6}$'::text)),
    CONSTRAINT produtos_tipo_produto_check CHECK ((tipo_produto = ANY (ARRAY['avulso'::text, 'kit'::text])))
);


ALTER TABLE public.produtos OWNER TO postgres;

--
-- Name: produtos_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.produtos ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.produtos_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: produtos_imagens_backup; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.produtos_imagens_backup (
    id bigint NOT NULL,
    backup_tag text NOT NULL,
    produto_id bigint NOT NULL,
    imagem_url text,
    imagem_thumbnail_url text,
    imagem_detalhe_url text,
    criado_em timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.produtos_imagens_backup OWNER TO postgres;

--
-- Name: produtos_imagens_backup_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.produtos_imagens_backup ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.produtos_imagens_backup_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: produtos_imagens_variantes; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.produtos_imagens_variantes (
    produto_id bigint NOT NULL,
    original_url text NOT NULL,
    thumbnail_url text NOT NULL,
    detalhe_url text NOT NULL,
    original_path text,
    thumbnail_path text NOT NULL,
    detalhe_path text NOT NULL,
    original_bytes bigint NOT NULL,
    thumbnail_bytes bigint NOT NULL,
    detalhe_bytes bigint NOT NULL,
    hash text NOT NULL,
    preparado_em timestamp with time zone DEFAULT now() NOT NULL,
    aplicado_em timestamp with time zone,
    CONSTRAINT produtos_imagens_variantes_detalhe_bytes_check CHECK ((detalhe_bytes > 0)),
    CONSTRAINT produtos_imagens_variantes_original_bytes_check CHECK ((original_bytes >= 0)),
    CONSTRAINT produtos_imagens_variantes_thumbnail_bytes_check CHECK ((thumbnail_bytes > 0))
);


ALTER TABLE public.produtos_imagens_variantes OWNER TO postgres;

--
-- Name: push_subscriptions; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.push_subscriptions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    endpoint text NOT NULL,
    p256dh text NOT NULL,
    auth text NOT NULL,
    user_agent text,
    ativo boolean DEFAULT true NOT NULL,
    criado_em timestamp with time zone DEFAULT now() NOT NULL,
    atualizado_em timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.push_subscriptions OWNER TO postgres;

--
-- Name: receitas_externas; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.receitas_externas (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tipo_refeicao character varying(50) NOT NULL,
    nome_receita character varying(255) NOT NULL,
    modo_preparo text,
    kcal_100g numeric(5,2),
    carb_100g numeric(5,2),
    prot_100g numeric(5,2),
    gord_100g numeric(5,2),
    criado_em timestamp with time zone DEFAULT timezone('utc'::text, now()),
    porcao integer
);


ALTER TABLE public.receitas_externas OWNER TO postgres;

--
-- Name: regioes_atendimento; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.regioes_atendimento (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    regiao text NOT NULL,
    uf character(2) NOT NULL,
    status text DEFAULT 'ativa'::text NOT NULL,
    criado_em timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    atualizado_em timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    CONSTRAINT regioes_atendimento_status_check CHECK ((status = ANY (ARRAY['ativa'::text, 'inativa'::text])))
);


ALTER TABLE public.regioes_atendimento OWNER TO postgres;

--
-- Name: tabela_taco; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.tabela_taco (
    id bigint NOT NULL,
    nome_alimento text NOT NULL,
    kcal_100g integer NOT NULL,
    carboidratos_100g numeric(5,1) NOT NULL,
    proteinas_100g numeric(5,1) NOT NULL,
    gorduras_100g numeric(5,1) NOT NULL
);


ALTER TABLE public.tabela_taco OWNER TO postgres;

--
-- Name: tabela_taco_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.tabela_taco ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.tabela_taco_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: trainer_plan_assignments; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.trainer_plan_assignments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    template_id uuid NOT NULL,
    trainer_id uuid NOT NULL,
    trainer_name text DEFAULT 'Treinador'::text NOT NULL,
    student_id uuid NOT NULL,
    student_email text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    sent_at timestamp with time zone DEFAULT now() NOT NULL,
    responded_at timestamp with time zone,
    activated_plan_id uuid,
    CONSTRAINT trainer_plan_assignments_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'accepted'::text, 'rejected'::text, 'cancelled'::text])))
);


ALTER TABLE public.trainer_plan_assignments OWNER TO postgres;

--
-- Name: trainer_plan_days; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.trainer_plan_days (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    template_id uuid NOT NULL,
    code text NOT NULL,
    title text NOT NULL,
    order_index integer NOT NULL,
    focus text,
    recommended_weekdays jsonb DEFAULT '[]'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.trainer_plan_days OWNER TO postgres;

--
-- Name: trainer_plan_exercises; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.trainer_plan_exercises (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    trainer_plan_day_id uuid NOT NULL,
    exercise_id bigint NOT NULL,
    substitute_exercise_id bigint,
    order_index integer NOT NULL,
    sets integer NOT NULL,
    repetition_min integer NOT NULL,
    repetition_max integer NOT NULL,
    rest_seconds integer DEFAULT 90 NOT NULL,
    load_guidance text,
    intensity_guidance text,
    technique text,
    notes text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT trainer_plan_exercises_check CHECK (((repetition_max >= repetition_min) AND (repetition_max <= 200))),
    CONSTRAINT trainer_plan_exercises_repetition_min_check CHECK (((repetition_min >= 1) AND (repetition_min <= 200))),
    CONSTRAINT trainer_plan_exercises_rest_seconds_check CHECK (((rest_seconds >= 0) AND (rest_seconds <= 1800))),
    CONSTRAINT trainer_plan_exercises_sets_check CHECK (((sets >= 1) AND (sets <= 20)))
);


ALTER TABLE public.trainer_plan_exercises OWNER TO postgres;

--
-- Name: trainer_plan_templates; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.trainer_plan_templates (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    trainer_id uuid NOT NULL,
    name text NOT NULL,
    level text DEFAULT 'personalizado'::text NOT NULL,
    duration_weeks integer DEFAULT 8 NOT NULL,
    weekly_frequency integer DEFAULT 3 NOT NULL,
    cardio_recommendations text,
    schedule_notes text,
    general_notes text,
    status text DEFAULT 'draft'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT trainer_plan_templates_duration_weeks_check CHECK (((duration_weeks >= 1) AND (duration_weeks <= 52))),
    CONSTRAINT trainer_plan_templates_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'published'::text, 'archived'::text]))),
    CONSTRAINT trainer_plan_templates_weekly_frequency_check CHECK (((weekly_frequency >= 1) AND (weekly_frequency <= 7)))
);


ALTER TABLE public.trainer_plan_templates OWNER TO postgres;

--
-- Name: training_day_exercises; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.training_day_exercises (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    training_day_id uuid NOT NULL,
    exercise_id bigint NOT NULL,
    order_index integer NOT NULL,
    sets integer NOT NULL,
    repetition_min integer NOT NULL,
    repetition_max integer NOT NULL,
    rest_seconds integer DEFAULT 90 NOT NULL,
    rir_target integer,
    rpe_target numeric,
    advanced_technique text,
    advanced_technique_instructions text,
    notes text,
    substitution_reason text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    substitute_exercise_id bigint
);


ALTER TABLE public.training_day_exercises OWNER TO postgres;

--
-- Name: training_days; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.training_days (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    training_plan_id uuid NOT NULL,
    code text NOT NULL,
    title text NOT NULL,
    order_index integer NOT NULL,
    focus text,
    recommended_weekdays jsonb DEFAULT '[]'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.training_days OWNER TO postgres;

--
-- Name: training_plan_progress; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.training_plan_progress (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    training_plan_id uuid NOT NULL,
    week_number integer NOT NULL,
    expected_sessions integer DEFAULT 0 NOT NULL,
    completed_sessions integer DEFAULT 0 NOT NULL,
    adherence_percentage numeric DEFAULT 0 NOT NULL,
    started_at date,
    completed_at date,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.training_plan_progress OWNER TO postgres;

--
-- Name: training_plans; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.training_plans (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    profile_id uuid,
    level text NOT NULL,
    name text NOT NULL,
    start_date date DEFAULT CURRENT_DATE NOT NULL,
    expected_end_date date NOT NULL,
    duration_weeks integer NOT NULL,
    current_week integer DEFAULT 1 NOT NULL,
    weekly_frequency integer NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    adherence_percentage numeric DEFAULT 0 NOT NULL,
    generated_by_ai boolean DEFAULT false NOT NULL,
    ai_model text,
    generation_version text DEFAULT 'treino-v1'::text NOT NULL,
    generation_payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    cardio_payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    validation_errors jsonb DEFAULT '[]'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT training_plans_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'active'::text, 'paused'::text, 'completed'::text, 'archived'::text, 'error'::text])))
);


ALTER TABLE public.training_plans OWNER TO postgres;

--
-- Name: training_profiles; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.training_profiles (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    sex text NOT NULL,
    age integer NOT NULL,
    training_experience_years numeric DEFAULT 0 NOT NULL,
    training_location text NOT NULL,
    goals jsonb DEFAULT '[]'::jsonb NOT NULL,
    restrictions_text text,
    current_level text,
    current_goal text,
    priority_muscle_group text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT training_profiles_age_check CHECK (((age >= 12) AND (age <= 90))),
    CONSTRAINT training_profiles_sex_check CHECK ((sex = ANY (ARRAY['masculino'::text, 'feminino'::text]))),
    CONSTRAINT training_profiles_training_location_check CHECK ((training_location = ANY (ARRAY['academia'::text, 'casa'::text])))
);


ALTER TABLE public.training_profiles OWNER TO postgres;

--
-- Name: training_session_exercises; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.training_session_exercises (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    training_session_id uuid NOT NULL,
    training_day_exercise_id uuid NOT NULL,
    completed boolean DEFAULT false NOT NULL,
    skipped boolean DEFAULT false NOT NULL,
    skip_reason text,
    load_used text,
    completed_repetitions text,
    perceived_difficulty text,
    notes text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.training_session_exercises OWNER TO postgres;

--
-- Name: training_sessions; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.training_sessions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    training_plan_id uuid NOT NULL,
    training_day_id uuid NOT NULL,
    started_at timestamp with time zone DEFAULT now() NOT NULL,
    completed_at timestamp with time zone,
    status text DEFAULT 'started'::text NOT NULL,
    perceived_difficulty text,
    notes text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT training_sessions_status_check CHECK ((status = ANY (ARRAY['started'::text, 'completed'::text, 'cancelled'::text])))
);


ALTER TABLE public.training_sessions OWNER TO postgres;

--
-- Name: user_profiles; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.user_profiles (
    id uuid NOT NULL,
    nome text DEFAULT ''::text NOT NULL,
    telefone text DEFAULT ''::text NOT NULL,
    endereco text DEFAULT ''::text NOT NULL,
    cidade text DEFAULT ''::text NOT NULL,
    estado text DEFAULT ''::text NOT NULL,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.user_profiles OWNER TO postgres;

--
-- Name: vw_funil_loja_diario; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.vw_funil_loja_diario WITH (security_invoker='true') AS
 WITH sessoes AS (
         SELECT ((loja_acessos.acessado_em AT TIME ZONE 'America/Sao_Paulo'::text))::date AS dia,
            COALESCE(NULLIF(loja_acessos.utm_source, ''::text), 'direto'::text) AS origem,
            COALESCE(NULLIF(loja_acessos.utm_campaign, ''::text), '(sem campanha)'::text) AS campanha,
            count(*) AS sessoes,
            count(*) FILTER (WHERE ((lower(COALESCE(loja_acessos.utm_source, ''::text)) = ANY (ARRAY['facebook'::text, 'instagram'::text, 'meta'::text, 'fb'::text])) OR (NULLIF(loja_acessos.fbclid, ''::text) IS NOT NULL) OR (NULLIF(loja_acessos.fbc, ''::text) IS NOT NULL))) AS sessoes_meta
           FROM public.loja_acessos
          GROUP BY (((loja_acessos.acessado_em AT TIME ZONE 'America/Sao_Paulo'::text))::date), COALESCE(NULLIF(loja_acessos.utm_source, ''::text), 'direto'::text), COALESCE(NULLIF(loja_acessos.utm_campaign, ''::text), '(sem campanha)'::text)
        ), eventos AS (
         SELECT ((e_1.ocorrido_em AT TIME ZONE 'America/Sao_Paulo'::text))::date AS dia,
            COALESCE(NULLIF(a.utm_source, ''::text), 'direto'::text) AS origem,
            COALESCE(NULLIF(a.utm_campaign, ''::text), '(sem campanha)'::text) AS campanha,
            count(*) FILTER (WHERE (e_1.event_name = 'product_view'::text)) AS produtos_visualizados,
            count(*) FILTER (WHERE (e_1.event_name = 'add_to_cart'::text)) AS adicoes_carrinho,
            count(DISTINCT e_1.sessao_id) FILTER (WHERE (e_1.event_name = 'add_to_cart'::text)) AS sessoes_carrinho,
            count(*) FILTER (WHERE (e_1.event_name = 'checkout_started'::text)) AS checkouts_iniciados,
            count(DISTINCT e_1.sessao_id) FILTER (WHERE (e_1.event_name = 'checkout_started'::text)) AS sessoes_checkout,
            count(*) FILTER (WHERE (e_1.event_name = 'payment_started'::text)) AS pagamentos_iniciados,
            count(*) FILTER (WHERE (e_1.event_name = 'whatsapp_click'::text)) AS cliques_whatsapp,
            count(*) FILTER (WHERE (e_1.event_name = 'instagram_click'::text)) AS cliques_instagram
           FROM (public.loja_eventos e_1
             LEFT JOIN public.loja_acessos a ON ((a.sessao_id = e_1.sessao_id)))
          GROUP BY (((e_1.ocorrido_em AT TIME ZONE 'America/Sao_Paulo'::text))::date), COALESCE(NULLIF(a.utm_source, ''::text), 'direto'::text), COALESCE(NULLIF(a.utm_campaign, ''::text), '(sem campanha)'::text)
        ), pedidos_criados AS (
         SELECT ((p.criado_em AT TIME ZONE 'America/Sao_Paulo'::text))::date AS dia,
            COALESCE(NULLIF((p.analytics_last_touch ->> 'utm_source'::text), ''::text), 'direto'::text) AS origem,
            COALESCE(NULLIF((p.analytics_last_touch ->> 'utm_campaign'::text), ''::text), '(sem campanha)'::text) AS campanha,
            count(*) AS pedidos_criados
           FROM public.pedidos p
          WHERE ((p.pedido_origem_id IS NULL) AND (COALESCE(p.tipo_venda, 'online'::text) = 'online'::text))
          GROUP BY (((p.criado_em AT TIME ZONE 'America/Sao_Paulo'::text))::date), COALESCE(NULLIF((p.analytics_last_touch ->> 'utm_source'::text), ''::text), 'direto'::text), COALESCE(NULLIF((p.analytics_last_touch ->> 'utm_campaign'::text), ''::text), '(sem campanha)'::text)
        ), pagamentos AS (
         SELECT ((COALESCE(p.pago_em, p.updated_at, p.criado_em) AT TIME ZONE 'America/Sao_Paulo'::text))::date AS dia,
            COALESCE(NULLIF((p.analytics_last_touch ->> 'utm_source'::text), ''::text), 'direto'::text) AS origem,
            COALESCE(NULLIF((p.analytics_last_touch ->> 'utm_campaign'::text), ''::text), '(sem campanha)'::text) AS campanha,
            count(*) AS pagamentos_aprovados,
            round(sum(COALESCE(p.credito_valor_original, p.valor_total, p.total, (0)::numeric)), 2) AS faturamento
           FROM public.pedidos p
          WHERE ((p.pedido_origem_id IS NULL) AND (COALESCE(p.tipo_venda, 'online'::text) = 'online'::text) AND (p.pagamento_status = 'approved'::text))
          GROUP BY (((COALESCE(p.pago_em, p.updated_at, p.criado_em) AT TIME ZONE 'America/Sao_Paulo'::text))::date), COALESCE(NULLIF((p.analytics_last_touch ->> 'utm_source'::text), ''::text), 'direto'::text), COALESCE(NULLIF((p.analytics_last_touch ->> 'utm_campaign'::text), ''::text), '(sem campanha)'::text)
        ), chaves AS (
         SELECT sessoes.dia,
            sessoes.origem,
            sessoes.campanha
           FROM sessoes
        UNION
         SELECT eventos.dia,
            eventos.origem,
            eventos.campanha
           FROM eventos
        UNION
         SELECT pedidos_criados.dia,
            pedidos_criados.origem,
            pedidos_criados.campanha
           FROM pedidos_criados
        UNION
         SELECT pagamentos.dia,
            pagamentos.origem,
            pagamentos.campanha
           FROM pagamentos
        )
 SELECT c.dia,
    c.origem,
    c.campanha,
    COALESCE(s.sessoes, (0)::bigint) AS sessoes_loja,
    COALESCE(s.sessoes_meta, (0)::bigint) AS sessoes_meta,
    COALESCE(e.produtos_visualizados, (0)::bigint) AS produtos_visualizados,
    COALESCE(e.adicoes_carrinho, (0)::bigint) AS adicoes_carrinho,
    COALESCE(e.checkouts_iniciados, (0)::bigint) AS checkouts_iniciados,
    COALESCE(e.pagamentos_iniciados, (0)::bigint) AS pagamentos_iniciados,
    COALESCE(pc.pedidos_criados, (0)::bigint) AS pedidos_criados,
    COALESCE(pg.pagamentos_aprovados, (0)::bigint) AS pagamentos_aprovados,
    COALESCE(pg.faturamento, (0)::numeric) AS faturamento,
    COALESCE(e.cliques_whatsapp, (0)::bigint) AS cliques_whatsapp,
    COALESCE(e.cliques_instagram, (0)::bigint) AS cliques_instagram,
    round(((100.0 * (COALESCE(e.sessoes_carrinho, (0)::bigint))::numeric) / (NULLIF(COALESCE(s.sessoes, (0)::bigint), 0))::numeric), 2) AS taxa_visita_carrinho,
    round(((100.0 * (COALESCE(e.sessoes_checkout, (0)::bigint))::numeric) / (NULLIF(COALESCE(e.sessoes_carrinho, (0)::bigint), 0))::numeric), 2) AS taxa_carrinho_checkout,
    round(((100.0 * (COALESCE(pg.pagamentos_aprovados, (0)::bigint))::numeric) / (NULLIF(COALESCE(e.sessoes_checkout, (0)::bigint), 0))::numeric), 2) AS taxa_checkout_pagamento,
    round(((100.0 * (COALESCE(pg.pagamentos_aprovados, (0)::bigint))::numeric) / (NULLIF(COALESCE(s.sessoes, (0)::bigint), 0))::numeric), 2) AS taxa_visita_compra
   FROM ((((chaves c
     LEFT JOIN sessoes s USING (dia, origem, campanha))
     LEFT JOIN eventos e USING (dia, origem, campanha))
     LEFT JOIN pedidos_criados pc USING (dia, origem, campanha))
     LEFT JOIN pagamentos pg USING (dia, origem, campanha));


ALTER VIEW public.vw_funil_loja_diario OWNER TO postgres;

--
-- Name: creditos_pagamento id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.creditos_pagamento ALTER COLUMN id SET DEFAULT nextval('public.creditos_pagamento_id_seq'::regclass);


--
-- Name: entrega_segredo entrega_segredo_pkey; Type: CONSTRAINT; Schema: private; Owner: postgres
--

ALTER TABLE ONLY private.entrega_segredo
    ADD CONSTRAINT entrega_segredo_pkey PRIMARY KEY (id);


--
-- Name: admin_usuario_roles admin_usuario_roles_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.admin_usuario_roles
    ADD CONSTRAINT admin_usuario_roles_pkey PRIMARY KEY (email, role);


--
-- Name: admin_usuarios admin_usuarios_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.admin_usuarios
    ADD CONSTRAINT admin_usuarios_pkey PRIMARY KEY (email);


--
-- Name: app_config app_config_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.app_config
    ADD CONSTRAINT app_config_pkey PRIMARY KEY (chave);


--
-- Name: canais_loja canais_loja_nome_rede_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.canais_loja
    ADD CONSTRAINT canais_loja_nome_rede_key UNIQUE (nome_rede);


--
-- Name: canais_loja canais_loja_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.canais_loja
    ADD CONSTRAINT canais_loja_pkey PRIMARY KEY (id);


--
-- Name: compras_insumos compras_insumos_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.compras_insumos
    ADD CONSTRAINT compras_insumos_pkey PRIMARY KEY (id);


--
-- Name: creditos_pagamento creditos_pagamento_chave_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.creditos_pagamento
    ADD CONSTRAINT creditos_pagamento_chave_key UNIQUE (chave);


--
-- Name: creditos_pagamento_movimentos creditos_pagamento_movimentos_pedido_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.creditos_pagamento_movimentos
    ADD CONSTRAINT creditos_pagamento_movimentos_pedido_id_key UNIQUE (pedido_id);


--
-- Name: creditos_pagamento_movimentos creditos_pagamento_movimentos_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.creditos_pagamento_movimentos
    ADD CONSTRAINT creditos_pagamento_movimentos_pkey PRIMARY KEY (id);


--
-- Name: creditos_pagamento creditos_pagamento_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.creditos_pagamento
    ADD CONSTRAINT creditos_pagamento_pkey PRIMARY KEY (id);


--
-- Name: cupons_desconto cupons_desconto_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cupons_desconto
    ADD CONSTRAINT cupons_desconto_pkey PRIMARY KEY (id);


--
-- Name: diario_dieta diario_dieta_cliente_id_data_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.diario_dieta
    ADD CONSTRAINT diario_dieta_cliente_id_data_key UNIQUE (cliente_id, data);


--
-- Name: diario_dieta diario_dieta_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.diario_dieta
    ADD CONSTRAINT diario_dieta_pkey PRIMARY KEY (id);


--
-- Name: documentos_fiscais documentos_fiscais_idempotency_key_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.documentos_fiscais
    ADD CONSTRAINT documentos_fiscais_idempotency_key_key UNIQUE (idempotency_key);


--
-- Name: documentos_fiscais documentos_fiscais_pedido_id_tipo_documento_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.documentos_fiscais
    ADD CONSTRAINT documentos_fiscais_pedido_id_tipo_documento_key UNIQUE (pedido_id, tipo_documento);


--
-- Name: documentos_fiscais documentos_fiscais_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.documentos_fiscais
    ADD CONSTRAINT documentos_fiscais_pkey PRIMARY KEY (id);


--
-- Name: empresa_auditoria empresa_auditoria_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.empresa_auditoria
    ADD CONSTRAINT empresa_auditoria_pkey PRIMARY KEY (id);


--
-- Name: empresas empresas_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.empresas
    ADD CONSTRAINT empresas_pkey PRIMARY KEY (id);


--
-- Name: empresas empresas_slug_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.empresas
    ADD CONSTRAINT empresas_slug_key UNIQUE (slug);


--
-- Name: entregas_historico entregas_historico_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.entregas_historico
    ADD CONSTRAINT entregas_historico_pkey PRIMARY KEY (id);


--
-- Name: estoque_reservas_kit estoque_reservas_kit_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.estoque_reservas_kit
    ADD CONSTRAINT estoque_reservas_kit_pkey PRIMARY KEY (id);


--
-- Name: exercise_catalog exercise_catalog_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exercise_catalog
    ADD CONSTRAINT exercise_catalog_pkey PRIMARY KEY (id);


--
-- Name: exercise_catalog exercise_catalog_slug_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exercise_catalog
    ADD CONSTRAINT exercise_catalog_slug_key UNIQUE (slug);


--
-- Name: exercise_substitutions exercise_substitutions_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exercise_substitutions
    ADD CONSTRAINT exercise_substitutions_pkey PRIMARY KEY (id);


--
-- Name: exercise_substitutions exercise_substitutions_unique; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exercise_substitutions
    ADD CONSTRAINT exercise_substitutions_unique UNIQUE (exercise_id, substitute_exercise_id);


--
-- Name: financeiro_categorias financeiro_categorias_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financeiro_categorias
    ADD CONSTRAINT financeiro_categorias_pkey PRIMARY KEY (id);


--
-- Name: financeiro_centros_custo financeiro_centros_custo_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financeiro_centros_custo
    ADD CONSTRAINT financeiro_centros_custo_pkey PRIMARY KEY (id);


--
-- Name: financeiro_fornecedores financeiro_fornecedores_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financeiro_fornecedores
    ADD CONSTRAINT financeiro_fornecedores_pkey PRIMARY KEY (id);


--
-- Name: financeiro_lancamentos financeiro_lancamentos_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financeiro_lancamentos
    ADD CONSTRAINT financeiro_lancamentos_pkey PRIMARY KEY (id);


--
-- Name: financeiro_parcelas financeiro_parcelas_lancamento_id_numero_parcela_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financeiro_parcelas
    ADD CONSTRAINT financeiro_parcelas_lancamento_id_numero_parcela_key UNIQUE (lancamento_id, numero_parcela);


--
-- Name: financeiro_parcelas financeiro_parcelas_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financeiro_parcelas
    ADD CONSTRAINT financeiro_parcelas_pkey PRIMARY KEY (id);


--
-- Name: fiscal_configuracoes fiscal_configuracoes_empresa_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fiscal_configuracoes
    ADD CONSTRAINT fiscal_configuracoes_empresa_id_key UNIQUE (empresa_id);


--
-- Name: fiscal_configuracoes fiscal_configuracoes_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fiscal_configuracoes
    ADD CONSTRAINT fiscal_configuracoes_pkey PRIMARY KEY (id);


--
-- Name: fiscal_eventos fiscal_eventos_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fiscal_eventos
    ADD CONSTRAINT fiscal_eventos_pkey PRIMARY KEY (id);


--
-- Name: fiscal_webhook_eventos fiscal_webhook_eventos_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fiscal_webhook_eventos
    ADD CONSTRAINT fiscal_webhook_eventos_pkey PRIMARY KEY (event_id);


--
-- Name: historico_refeicoes historico_refeicoes_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.historico_refeicoes
    ADD CONSTRAINT historico_refeicoes_pkey PRIMARY KEY (id);


--
-- Name: insumos insumos_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.insumos
    ADD CONSTRAINT insumos_pkey PRIMARY KEY (id);


--
-- Name: itens_pedido itens_pedido_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.itens_pedido
    ADD CONSTRAINT itens_pedido_pkey PRIMARY KEY (id);


--
-- Name: loja_acessos loja_acessos_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.loja_acessos
    ADD CONSTRAINT loja_acessos_pkey PRIMARY KEY (id);


--
-- Name: loja_acessos loja_acessos_sessao_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.loja_acessos
    ADD CONSTRAINT loja_acessos_sessao_id_key UNIQUE (sessao_id);


--
-- Name: loja_eventos loja_eventos_event_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.loja_eventos
    ADD CONSTRAINT loja_eventos_event_id_key UNIQUE (event_id);


--
-- Name: loja_eventos loja_eventos_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.loja_eventos
    ADD CONSTRAINT loja_eventos_pkey PRIMARY KEY (id);


--
-- Name: marketing_ai_budget_alerts marketing_ai_budget_alerts_cycle_month_level_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_ai_budget_alerts
    ADD CONSTRAINT marketing_ai_budget_alerts_cycle_month_level_key UNIQUE (cycle_month, level);


--
-- Name: marketing_ai_budget_alerts marketing_ai_budget_alerts_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_ai_budget_alerts
    ADD CONSTRAINT marketing_ai_budget_alerts_pkey PRIMARY KEY (id);


--
-- Name: marketing_ai_budget_settings marketing_ai_budget_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_ai_budget_settings
    ADD CONSTRAINT marketing_ai_budget_settings_pkey PRIMARY KEY (singleton);


--
-- Name: marketing_ai_usage_allocations marketing_ai_usage_allocations_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_ai_usage_allocations
    ADD CONSTRAINT marketing_ai_usage_allocations_pkey PRIMARY KEY (id);


--
-- Name: marketing_ai_usage marketing_ai_usage_idempotency_key_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_ai_usage
    ADD CONSTRAINT marketing_ai_usage_idempotency_key_key UNIQUE (idempotency_key);


--
-- Name: marketing_ai_usage marketing_ai_usage_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_ai_usage
    ADD CONSTRAINT marketing_ai_usage_pkey PRIMARY KEY (id);


--
-- Name: marketing_assets marketing_assets_content_id_storage_path_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_assets
    ADD CONSTRAINT marketing_assets_content_id_storage_path_key UNIQUE (content_id, storage_path);


--
-- Name: marketing_assets marketing_assets_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_assets
    ADD CONSTRAINT marketing_assets_pkey PRIMARY KEY (id);


--
-- Name: marketing_audit_logs marketing_audit_logs_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_audit_logs
    ADD CONSTRAINT marketing_audit_logs_pkey PRIMARY KEY (id);


--
-- Name: marketing_brand_assets marketing_brand_assets_brand_profile_id_asset_type_version_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_brand_assets
    ADD CONSTRAINT marketing_brand_assets_brand_profile_id_asset_type_version_key UNIQUE (brand_profile_id, asset_type, version);


--
-- Name: marketing_brand_assets marketing_brand_assets_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_brand_assets
    ADD CONSTRAINT marketing_brand_assets_pkey PRIMARY KEY (id);


--
-- Name: marketing_brand_assets marketing_brand_assets_storage_path_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_brand_assets
    ADD CONSTRAINT marketing_brand_assets_storage_path_key UNIQUE (storage_path);


--
-- Name: marketing_brand_profiles marketing_brand_profiles_name_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_brand_profiles
    ADD CONSTRAINT marketing_brand_profiles_name_key UNIQUE (name);


--
-- Name: marketing_brand_profiles marketing_brand_profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_brand_profiles
    ADD CONSTRAINT marketing_brand_profiles_pkey PRIMARY KEY (id);


--
-- Name: marketing_campaigns marketing_campaigns_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_campaigns
    ADD CONSTRAINT marketing_campaigns_pkey PRIMARY KEY (id);


--
-- Name: marketing_comments marketing_comments_instagram_comment_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_comments
    ADD CONSTRAINT marketing_comments_instagram_comment_id_key UNIQUE (instagram_comment_id);


--
-- Name: marketing_comments marketing_comments_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_comments
    ADD CONSTRAINT marketing_comments_pkey PRIMARY KEY (id);


--
-- Name: marketing_content_cards marketing_content_cards_content_id_position_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_content_cards
    ADD CONSTRAINT marketing_content_cards_content_id_position_key UNIQUE (content_id, "position");


--
-- Name: marketing_content_cards marketing_content_cards_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_content_cards
    ADD CONSTRAINT marketing_content_cards_pkey PRIMARY KEY (id);


--
-- Name: marketing_content_radar marketing_content_radar_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_content_radar
    ADD CONSTRAINT marketing_content_radar_pkey PRIMARY KEY (id);


--
-- Name: marketing_content_radar marketing_content_radar_research_key_source_url_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_content_radar
    ADD CONSTRAINT marketing_content_radar_research_key_source_url_key UNIQUE (research_key, source_url);


--
-- Name: marketing_content_versions marketing_content_versions_content_id_revision_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_content_versions
    ADD CONSTRAINT marketing_content_versions_content_id_revision_key UNIQUE (content_id, revision);


--
-- Name: marketing_content_versions marketing_content_versions_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_content_versions
    ADD CONSTRAINT marketing_content_versions_pkey PRIMARY KEY (id);


--
-- Name: marketing_contents marketing_contents_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_contents
    ADD CONSTRAINT marketing_contents_pkey PRIMARY KEY (id);


--
-- Name: marketing_edit_history marketing_edit_history_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_edit_history
    ADD CONSTRAINT marketing_edit_history_pkey PRIMARY KEY (id);


--
-- Name: marketing_engagement_suggestions marketing_engagement_suggestions_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_engagement_suggestions
    ADD CONSTRAINT marketing_engagement_suggestions_pkey PRIMARY KEY (id);


--
-- Name: marketing_engagement_suggestions marketing_engagement_suggestions_suggestion_date_category_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_engagement_suggestions
    ADD CONSTRAINT marketing_engagement_suggestions_suggestion_date_category_key UNIQUE (suggestion_date, category);


--
-- Name: marketing_engagement_suggestions marketing_engagement_suggestions_suggestion_date_slot_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_engagement_suggestions
    ADD CONSTRAINT marketing_engagement_suggestions_suggestion_date_slot_key UNIQUE (suggestion_date, slot);


--
-- Name: marketing_generation_batches marketing_generation_batches_idempotency_key_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_generation_batches
    ADD CONSTRAINT marketing_generation_batches_idempotency_key_key UNIQUE (idempotency_key);


--
-- Name: marketing_generation_batches marketing_generation_batches_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_generation_batches
    ADD CONSTRAINT marketing_generation_batches_pkey PRIMARY KEY (id);


--
-- Name: marketing_generation_jobs marketing_generation_jobs_idempotency_key_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_generation_jobs
    ADD CONSTRAINT marketing_generation_jobs_idempotency_key_key UNIQUE (idempotency_key);


--
-- Name: marketing_generation_jobs marketing_generation_jobs_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_generation_jobs
    ADD CONSTRAINT marketing_generation_jobs_pkey PRIMARY KEY (id);


--
-- Name: marketing_instagram_accounts marketing_instagram_accounts_instagram_user_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_instagram_accounts
    ADD CONSTRAINT marketing_instagram_accounts_instagram_user_id_key UNIQUE (instagram_user_id);


--
-- Name: marketing_instagram_accounts marketing_instagram_accounts_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_instagram_accounts
    ADD CONSTRAINT marketing_instagram_accounts_pkey PRIMARY KEY (id);


--
-- Name: marketing_instagram_credentials marketing_instagram_credentials_account_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_instagram_credentials
    ADD CONSTRAINT marketing_instagram_credentials_account_id_key UNIQUE (account_id);


--
-- Name: marketing_instagram_credentials marketing_instagram_credentials_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_instagram_credentials
    ADD CONSTRAINT marketing_instagram_credentials_pkey PRIMARY KEY (id);


--
-- Name: marketing_instagram_posts marketing_instagram_posts_instagram_media_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_instagram_posts
    ADD CONSTRAINT marketing_instagram_posts_instagram_media_id_key UNIQUE (instagram_media_id);


--
-- Name: marketing_instagram_posts marketing_instagram_posts_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_instagram_posts
    ADD CONSTRAINT marketing_instagram_posts_pkey PRIMARY KEY (id);


--
-- Name: marketing_metrics marketing_metrics_instagram_media_id_metric_name_captured_a_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_metrics
    ADD CONSTRAINT marketing_metrics_instagram_media_id_metric_name_captured_a_key UNIQUE (instagram_media_id, metric_name, captured_at);


--
-- Name: marketing_metrics marketing_metrics_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_metrics
    ADD CONSTRAINT marketing_metrics_pkey PRIMARY KEY (id);


--
-- Name: marketing_oauth_states marketing_oauth_states_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_oauth_states
    ADD CONSTRAINT marketing_oauth_states_pkey PRIMARY KEY (state_hash);


--
-- Name: marketing_product_assets marketing_product_assets_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_product_assets
    ADD CONSTRAINT marketing_product_assets_pkey PRIMARY KEY (id);


--
-- Name: marketing_product_assets marketing_product_assets_sha256_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_product_assets
    ADD CONSTRAINT marketing_product_assets_sha256_key UNIQUE (sha256);


--
-- Name: marketing_product_assets marketing_product_assets_storage_path_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_product_assets
    ADD CONSTRAINT marketing_product_assets_storage_path_key UNIQUE (storage_path);


--
-- Name: marketing_publish_attempts marketing_publish_attempts_content_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_publish_attempts
    ADD CONSTRAINT marketing_publish_attempts_content_id_key UNIQUE (content_id);


--
-- Name: marketing_publish_attempts marketing_publish_attempts_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_publish_attempts
    ADD CONSTRAINT marketing_publish_attempts_pkey PRIMARY KEY (id);


--
-- Name: marketing_radar_runs marketing_radar_runs_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_radar_runs
    ADD CONSTRAINT marketing_radar_runs_pkey PRIMARY KEY (research_key);


--
-- Name: marketing_suggested_replies marketing_suggested_replies_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_suggested_replies
    ADD CONSTRAINT marketing_suggested_replies_pkey PRIMARY KEY (id);


--
-- Name: marketing_sync_runs marketing_sync_runs_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_sync_runs
    ADD CONSTRAINT marketing_sync_runs_pkey PRIMARY KEY (id);


--
-- Name: marketing_user_roles marketing_user_roles_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_user_roles
    ADD CONSTRAINT marketing_user_roles_pkey PRIMARY KEY (email);


--
-- Name: meta_capi_entregas meta_capi_entregas_event_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.meta_capi_entregas
    ADD CONSTRAINT meta_capi_entregas_event_id_key UNIQUE (event_id);


--
-- Name: meta_capi_entregas meta_capi_entregas_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.meta_capi_entregas
    ADD CONSTRAINT meta_capi_entregas_pkey PRIMARY KEY (id);


--
-- Name: native_push_tokens native_push_tokens_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.native_push_tokens
    ADD CONSTRAINT native_push_tokens_pkey PRIMARY KEY (id);


--
-- Name: native_push_tokens native_push_tokens_token_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.native_push_tokens
    ADD CONSTRAINT native_push_tokens_token_key UNIQUE (token);


--
-- Name: notification_deliveries notification_deliveries_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notification_deliveries
    ADD CONSTRAINT notification_deliveries_pkey PRIMARY KEY (id);


--
-- Name: notification_inbox notification_inbox_pedido_usuario_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notification_inbox
    ADD CONSTRAINT notification_inbox_pedido_usuario_key UNIQUE (pedido_id, user_id);


--
-- Name: notification_inbox notification_inbox_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notification_inbox
    ADD CONSTRAINT notification_inbox_pkey PRIMARY KEY (id);


--
-- Name: notification_inbox notification_inbox_schedule_id_user_id_referencia_data_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notification_inbox
    ADD CONSTRAINT notification_inbox_schedule_id_user_id_referencia_data_key UNIQUE (schedule_id, user_id, referencia_data);


--
-- Name: notification_schedules notification_schedules_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notification_schedules
    ADD CONSTRAINT notification_schedules_pkey PRIMARY KEY (id);


--
-- Name: pedidos pedidos_checkout_unique; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pedidos
    ADD CONSTRAINT pedidos_checkout_unique UNIQUE (cliente_id, checkout_idempotencia);


--
-- Name: pedidos pedidos_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pedidos
    ADD CONSTRAINT pedidos_pkey PRIMARY KEY (id);


--
-- Name: pedidos pedidos_plano_numero_unique; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pedidos
    ADD CONSTRAINT pedidos_plano_numero_unique UNIQUE (plano_id, entrega_numero);


--
-- Name: perfis_clientes perfis_clientes_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.perfis_clientes
    ADD CONSTRAINT perfis_clientes_pkey PRIMARY KEY (id);


--
-- Name: perfis perfis_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.perfis
    ADD CONSTRAINT perfis_pkey PRIMARY KEY (id);


--
-- Name: plano_nutri_ai_usage plano_nutri_ai_usage_idempotency_key_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.plano_nutri_ai_usage
    ADD CONSTRAINT plano_nutri_ai_usage_idempotency_key_key UNIQUE (idempotency_key);


--
-- Name: plano_nutri_ai_usage plano_nutri_ai_usage_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.plano_nutri_ai_usage
    ADD CONSTRAINT plano_nutri_ai_usage_pkey PRIMARY KEY (id);


--
-- Name: planos_gerados planos_gerados_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.planos_gerados
    ADD CONSTRAINT planos_gerados_pkey PRIMARY KEY (id);


--
-- Name: planos_marmitas_historico planos_marmitas_historico_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.planos_marmitas_historico
    ADD CONSTRAINT planos_marmitas_historico_pkey PRIMARY KEY (id);


--
-- Name: planos_marmitas planos_marmitas_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.planos_marmitas
    ADD CONSTRAINT planos_marmitas_pkey PRIMARY KEY (id);


--
-- Name: planos_requisicoes planos_requisicoes_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.planos_requisicoes
    ADD CONSTRAINT planos_requisicoes_pkey PRIMARY KEY (id);


--
-- Name: premium_audit premium_audit_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_audit
    ADD CONSTRAINT premium_audit_pkey PRIMARY KEY (id);


--
-- Name: premium_checkouts premium_checkouts_gateway_payment_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_checkouts
    ADD CONSTRAINT premium_checkouts_gateway_payment_id_key UNIQUE (gateway_payment_id);


--
-- Name: premium_checkouts premium_checkouts_gateway_preference_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_checkouts
    ADD CONSTRAINT premium_checkouts_gateway_preference_id_key UNIQUE (gateway_preference_id);


--
-- Name: premium_checkouts premium_checkouts_idempotency_key_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_checkouts
    ADD CONSTRAINT premium_checkouts_idempotency_key_key UNIQUE (idempotency_key);


--
-- Name: premium_checkouts premium_checkouts_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_checkouts
    ADD CONSTRAINT premium_checkouts_pkey PRIMARY KEY (id);


--
-- Name: premium_email_outbox premium_email_outbox_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_email_outbox
    ADD CONSTRAINT premium_email_outbox_pkey PRIMARY KEY (id);


--
-- Name: premium_email_outbox premium_email_outbox_template_code_pending_benefit_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_email_outbox
    ADD CONSTRAINT premium_email_outbox_template_code_pending_benefit_id_key UNIQUE (template_code, pending_benefit_id);


--
-- Name: premium_email_templates premium_email_templates_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_email_templates
    ADD CONSTRAINT premium_email_templates_pkey PRIMARY KEY (code);


--
-- Name: premium_grants premium_grants_idempotency_key_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_grants
    ADD CONSTRAINT premium_grants_idempotency_key_key UNIQUE (idempotency_key);


--
-- Name: premium_grants premium_grants_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_grants
    ADD CONSTRAINT premium_grants_pkey PRIMARY KEY (id);


--
-- Name: premium_import_batches premium_import_batches_partner_id_reference_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_import_batches
    ADD CONSTRAINT premium_import_batches_partner_id_reference_key UNIQUE (partner_id, reference);


--
-- Name: premium_import_batches premium_import_batches_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_import_batches
    ADD CONSTRAINT premium_import_batches_pkey PRIMARY KEY (id);


--
-- Name: premium_import_rows premium_import_rows_batch_id_row_number_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_import_rows
    ADD CONSTRAINT premium_import_rows_batch_id_row_number_key UNIQUE (batch_id, row_number);


--
-- Name: premium_import_rows premium_import_rows_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_import_rows
    ADD CONSTRAINT premium_import_rows_pkey PRIMARY KEY (id);


--
-- Name: premium_partners premium_partners_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_partners
    ADD CONSTRAINT premium_partners_pkey PRIMARY KEY (id);


--
-- Name: premium_payment_events premium_payment_events_gateway_gateway_event_id_status_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_payment_events
    ADD CONSTRAINT premium_payment_events_gateway_gateway_event_id_status_key UNIQUE (gateway, gateway_event_id, status);


--
-- Name: premium_payment_events premium_payment_events_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_payment_events
    ADD CONSTRAINT premium_payment_events_pkey PRIMARY KEY (id);


--
-- Name: premium_pending_benefits premium_pending_benefits_import_row_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_pending_benefits
    ADD CONSTRAINT premium_pending_benefits_import_row_id_key UNIQUE (import_row_id);


--
-- Name: premium_pending_benefits premium_pending_benefits_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_pending_benefits
    ADD CONSTRAINT premium_pending_benefits_pkey PRIMARY KEY (id);


--
-- Name: premium_plans premium_plans_code_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_plans
    ADD CONSTRAINT premium_plans_code_key UNIQUE (code);


--
-- Name: premium_plans premium_plans_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_plans
    ADD CONSTRAINT premium_plans_pkey PRIMARY KEY (id);


--
-- Name: premium_resource_periods premium_resource_periods_grant_id_resource_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_resource_periods
    ADD CONSTRAINT premium_resource_periods_grant_id_resource_key UNIQUE (grant_id, resource);


--
-- Name: premium_resource_periods premium_resource_periods_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_resource_periods
    ADD CONSTRAINT premium_resource_periods_pkey PRIMARY KEY (id);


--
-- Name: premium_settings premium_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_settings
    ADD CONSTRAINT premium_settings_pkey PRIMARY KEY (id);


--
-- Name: premium_usage_events premium_usage_events_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_usage_events
    ADD CONSTRAINT premium_usage_events_pkey PRIMARY KEY (id);


--
-- Name: produtos_imagens_backup produtos_imagens_backup_backup_tag_produto_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.produtos_imagens_backup
    ADD CONSTRAINT produtos_imagens_backup_backup_tag_produto_id_key UNIQUE (backup_tag, produto_id);


--
-- Name: produtos_imagens_backup produtos_imagens_backup_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.produtos_imagens_backup
    ADD CONSTRAINT produtos_imagens_backup_pkey PRIMARY KEY (id);


--
-- Name: produtos_imagens_variantes produtos_imagens_variantes_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.produtos_imagens_variantes
    ADD CONSTRAINT produtos_imagens_variantes_pkey PRIMARY KEY (produto_id);


--
-- Name: produtos produtos_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.produtos
    ADD CONSTRAINT produtos_pkey PRIMARY KEY (id);


--
-- Name: push_subscriptions push_subscriptions_endpoint_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.push_subscriptions
    ADD CONSTRAINT push_subscriptions_endpoint_key UNIQUE (endpoint);


--
-- Name: push_subscriptions push_subscriptions_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.push_subscriptions
    ADD CONSTRAINT push_subscriptions_pkey PRIMARY KEY (id);


--
-- Name: receitas_externas receitas_externas_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.receitas_externas
    ADD CONSTRAINT receitas_externas_pkey PRIMARY KEY (id);


--
-- Name: regioes_atendimento regioes_atendimento_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.regioes_atendimento
    ADD CONSTRAINT regioes_atendimento_pkey PRIMARY KEY (id);


--
-- Name: regioes_atendimento regioes_atendimento_regiao_uf_unique; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.regioes_atendimento
    ADD CONSTRAINT regioes_atendimento_regiao_uf_unique UNIQUE (regiao, uf);


--
-- Name: tabela_taco tabela_taco_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.tabela_taco
    ADD CONSTRAINT tabela_taco_pkey PRIMARY KEY (id);


--
-- Name: trainer_plan_assignments trainer_plan_assignments_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.trainer_plan_assignments
    ADD CONSTRAINT trainer_plan_assignments_pkey PRIMARY KEY (id);


--
-- Name: trainer_plan_days trainer_plan_days_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.trainer_plan_days
    ADD CONSTRAINT trainer_plan_days_pkey PRIMARY KEY (id);


--
-- Name: trainer_plan_days trainer_plan_days_template_id_code_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.trainer_plan_days
    ADD CONSTRAINT trainer_plan_days_template_id_code_key UNIQUE (template_id, code);


--
-- Name: trainer_plan_exercises trainer_plan_exercises_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.trainer_plan_exercises
    ADD CONSTRAINT trainer_plan_exercises_pkey PRIMARY KEY (id);


--
-- Name: trainer_plan_templates trainer_plan_templates_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.trainer_plan_templates
    ADD CONSTRAINT trainer_plan_templates_pkey PRIMARY KEY (id);


--
-- Name: training_day_exercises training_day_exercises_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_day_exercises
    ADD CONSTRAINT training_day_exercises_pkey PRIMARY KEY (id);


--
-- Name: training_days training_days_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_days
    ADD CONSTRAINT training_days_pkey PRIMARY KEY (id);


--
-- Name: training_plan_progress training_plan_progress_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_plan_progress
    ADD CONSTRAINT training_plan_progress_pkey PRIMARY KEY (id);


--
-- Name: training_plan_progress training_plan_progress_training_plan_id_week_number_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_plan_progress
    ADD CONSTRAINT training_plan_progress_training_plan_id_week_number_key UNIQUE (training_plan_id, week_number);


--
-- Name: training_plans training_plans_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_plans
    ADD CONSTRAINT training_plans_pkey PRIMARY KEY (id);


--
-- Name: training_profiles training_profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_profiles
    ADD CONSTRAINT training_profiles_pkey PRIMARY KEY (id);


--
-- Name: training_profiles training_profiles_user_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_profiles
    ADD CONSTRAINT training_profiles_user_id_key UNIQUE (user_id);


--
-- Name: training_session_exercises training_session_exercises_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_session_exercises
    ADD CONSTRAINT training_session_exercises_pkey PRIMARY KEY (id);


--
-- Name: training_sessions training_sessions_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_sessions
    ADD CONSTRAINT training_sessions_pkey PRIMARY KEY (id);


--
-- Name: user_profiles user_profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.user_profiles
    ADD CONSTRAINT user_profiles_pkey PRIMARY KEY (id);


--
-- Name: admin_usuario_roles_user_role_uidx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX admin_usuario_roles_user_role_uidx ON public.admin_usuario_roles USING btree (user_id, role) WHERE (user_id IS NOT NULL);


--
-- Name: app_config_empresa_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX app_config_empresa_idx ON public.app_config USING btree (empresa_id);


--
-- Name: canais_loja_empresa_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX canais_loja_empresa_idx ON public.canais_loja USING btree (empresa_id);


--
-- Name: creditos_pagamento_chave_normalizada_uidx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX creditos_pagamento_chave_normalizada_uidx ON public.creditos_pagamento USING btree (upper(btrim((chave)::text)));


--
-- Name: creditos_pagamento_movimentos_credito_status_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX creditos_pagamento_movimentos_credito_status_idx ON public.creditos_pagamento_movimentos USING btree (credito_id, status);


--
-- Name: documentos_fiscais_configuracao_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX documentos_fiscais_configuracao_idx ON public.documentos_fiscais USING btree (configuracao_id);


--
-- Name: documentos_fiscais_empresa_data_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX documentos_fiscais_empresa_data_idx ON public.documentos_fiscais USING btree (empresa_id, solicitado_em DESC);


--
-- Name: documentos_fiscais_fila_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX documentos_fiscais_fila_idx ON public.documentos_fiscais USING btree (status, proxima_tentativa_em, solicitado_em) WHERE (status = ANY (ARRAY['pending'::text, 'error'::text]));


--
-- Name: documentos_fiscais_pedido_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX documentos_fiscais_pedido_idx ON public.documentos_fiscais USING btree (pedido_id);


--
-- Name: documentos_fiscais_solicitado_por_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX documentos_fiscais_solicitado_por_idx ON public.documentos_fiscais USING btree (solicitado_por);


--
-- Name: empresa_auditoria_administrador_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX empresa_auditoria_administrador_idx ON public.empresa_auditoria USING btree (administrador_id);


--
-- Name: empresa_auditoria_empresa_data_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX empresa_auditoria_empresa_data_idx ON public.empresa_auditoria USING btree (empresa_id, alterado_em DESC);


--
-- Name: empresas_ativa_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX empresas_ativa_idx ON public.empresas USING btree (ativo, principal) WHERE ativo;


--
-- Name: empresas_uma_principal_uidx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX empresas_uma_principal_uidx ON public.empresas USING btree (principal) WHERE principal;


--
-- Name: entregas_historico_ator_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX entregas_historico_ator_idx ON public.entregas_historico USING btree (ator_id) WHERE (ator_id IS NOT NULL);


--
-- Name: entregas_historico_entregador_anterior_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX entregas_historico_entregador_anterior_idx ON public.entregas_historico USING btree (entregador_anterior_id) WHERE (entregador_anterior_id IS NOT NULL);


--
-- Name: entregas_historico_entregador_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX entregas_historico_entregador_idx ON public.entregas_historico USING btree (entregador_novo_id, criado_em DESC) WHERE (entregador_novo_id IS NOT NULL);


--
-- Name: entregas_historico_pedido_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX entregas_historico_pedido_idx ON public.entregas_historico USING btree (pedido_id, criado_em DESC);


--
-- Name: estoque_reservas_kit_entrega_produto_reservado_uidx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX estoque_reservas_kit_entrega_produto_reservado_uidx ON public.estoque_reservas_kit USING btree (pedido_entrega_id, produto_id) WHERE (status = 'reservado'::text);


--
-- Name: estoque_reservas_kit_pedido_status_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX estoque_reservas_kit_pedido_status_idx ON public.estoque_reservas_kit USING btree (pedido_id, status);


--
-- Name: estoque_reservas_kit_produto_status_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX estoque_reservas_kit_produto_status_idx ON public.estoque_reservas_kit USING btree (produto_id, status);


--
-- Name: financeiro_categorias_tipo_nome_uidx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX financeiro_categorias_tipo_nome_uidx ON public.financeiro_categorias USING btree (tipo, lower(nome));


--
-- Name: financeiro_centros_custo_nome_uidx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX financeiro_centros_custo_nome_uidx ON public.financeiro_centros_custo USING btree (lower(nome));


--
-- Name: financeiro_fornecedores_nome_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX financeiro_fornecedores_nome_idx ON public.financeiro_fornecedores USING btree (lower(nome_razao_social));


--
-- Name: financeiro_lancamentos_categoria_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX financeiro_lancamentos_categoria_idx ON public.financeiro_lancamentos USING btree (categoria_id);


--
-- Name: financeiro_lancamentos_centro_custo_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX financeiro_lancamentos_centro_custo_idx ON public.financeiro_lancamentos USING btree (centro_custo_id);


--
-- Name: financeiro_lancamentos_criado_por_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX financeiro_lancamentos_criado_por_idx ON public.financeiro_lancamentos USING btree (criado_por);


--
-- Name: financeiro_lancamentos_data_compra_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX financeiro_lancamentos_data_compra_idx ON public.financeiro_lancamentos USING btree (data_compra DESC);


--
-- Name: financeiro_lancamentos_fornecedor_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX financeiro_lancamentos_fornecedor_idx ON public.financeiro_lancamentos USING btree (fornecedor_id);


--
-- Name: financeiro_lancamentos_insumo_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX financeiro_lancamentos_insumo_idx ON public.financeiro_lancamentos USING btree (insumo_id) WHERE (insumo_id IS NOT NULL);


--
-- Name: financeiro_lancamentos_tipo_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX financeiro_lancamentos_tipo_idx ON public.financeiro_lancamentos USING btree (tipo);


--
-- Name: financeiro_parcelas_pagamento_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX financeiro_parcelas_pagamento_idx ON public.financeiro_parcelas USING btree (data_pagamento) WHERE (status = 'pago'::text);


--
-- Name: financeiro_parcelas_pago_por_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX financeiro_parcelas_pago_por_idx ON public.financeiro_parcelas USING btree (pago_por) WHERE (pago_por IS NOT NULL);


--
-- Name: financeiro_parcelas_vencimento_status_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX financeiro_parcelas_vencimento_status_idx ON public.financeiro_parcelas USING btree (status, data_vencimento);


--
-- Name: fiscal_configuracoes_atualizado_por_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX fiscal_configuracoes_atualizado_por_idx ON public.fiscal_configuracoes USING btree (atualizado_por);


--
-- Name: fiscal_eventos_ator_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX fiscal_eventos_ator_idx ON public.fiscal_eventos USING btree (ator_id);


--
-- Name: fiscal_eventos_documento_data_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX fiscal_eventos_documento_data_idx ON public.fiscal_eventos USING btree (documento_fiscal_id, criado_em DESC);


--
-- Name: fiscal_webhook_eventos_documento_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX fiscal_webhook_eventos_documento_idx ON public.fiscal_webhook_eventos USING btree (documento_fiscal_id);


--
-- Name: idx_admin_usuario_roles_role; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_admin_usuario_roles_role ON public.admin_usuario_roles USING btree (role, ativo);


--
-- Name: idx_cupons_desconto_cliente_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_cupons_desconto_cliente_status ON public.cupons_desconto USING btree (cliente_id, status, data_validade);


--
-- Name: idx_cupons_desconto_primeiro_cadastro; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX idx_cupons_desconto_primeiro_cadastro ON public.cupons_desconto USING btree (cliente_id) WHERE (percentual_desconto = (30)::numeric);


--
-- Name: idx_exercise_catalog_generation_order; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_exercise_catalog_generation_order ON public.exercise_catalog USING btree (audience, exercise_order_priority, primary_muscle_group) WHERE (is_active = true);


--
-- Name: idx_exercise_catalog_similarity_group; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_exercise_catalog_similarity_group ON public.exercise_catalog USING btree (similarity_group) WHERE (is_active = true);


--
-- Name: idx_exercise_substitutions_exercise; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_exercise_substitutions_exercise ON public.exercise_substitutions USING btree (exercise_id, priority) WHERE (is_active = true);


--
-- Name: idx_exercise_substitutions_substitute; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_exercise_substitutions_substitute ON public.exercise_substitutions USING btree (substitute_exercise_id);


--
-- Name: idx_historico_cliente_data; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_historico_cliente_data ON public.historico_refeicoes USING btree (cliente_id, data_consumo);


--
-- Name: idx_historico_refeicoes_cliente_data; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_historico_refeicoes_cliente_data ON public.historico_refeicoes USING btree (cliente_id, data_consumo DESC);


--
-- Name: idx_pedidos_cielo_payment_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_pedidos_cielo_payment_id ON public.pedidos USING btree (cielo_payment_id) WHERE (cielo_payment_id IS NOT NULL);


--
-- Name: idx_pedidos_cliente_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_pedidos_cliente_id ON public.pedidos USING btree (cliente_id);


--
-- Name: idx_pedidos_created_at; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_pedidos_created_at ON public.pedidos USING btree (created_at DESC);


--
-- Name: idx_pedidos_criado_em; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_pedidos_criado_em ON public.pedidos USING btree (criado_em DESC);


--
-- Name: idx_pedidos_mercado_pago_payment_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_pedidos_mercado_pago_payment_id ON public.pedidos USING btree (mercado_pago_payment_id);


--
-- Name: idx_pedidos_mercado_pago_status_detail; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_pedidos_mercado_pago_status_detail ON public.pedidos USING btree (mercado_pago_status_detail);


--
-- Name: idx_pedidos_pagamento_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_pedidos_pagamento_status ON public.pedidos USING btree (pagamento_status);


--
-- Name: idx_pedidos_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_pedidos_status ON public.pedidos USING btree (status);


--
-- Name: idx_produtos_ativo; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_produtos_ativo ON public.produtos USING btree (ativo);


--
-- Name: idx_produtos_categoria; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_produtos_categoria ON public.produtos USING btree (categoria);


--
-- Name: idx_regioes_atendimento_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_regioes_atendimento_status ON public.regioes_atendimento USING btree (status, regiao);


--
-- Name: idx_trainer_assignments_active_plan; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_trainer_assignments_active_plan ON public.trainer_plan_assignments USING btree (activated_plan_id) WHERE (activated_plan_id IS NOT NULL);


--
-- Name: idx_trainer_assignments_pending_unique; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX idx_trainer_assignments_pending_unique ON public.trainer_plan_assignments USING btree (template_id, student_id) WHERE (status = 'pending'::text);


--
-- Name: idx_trainer_assignments_student; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_trainer_assignments_student ON public.trainer_plan_assignments USING btree (student_id, status, sent_at DESC);


--
-- Name: idx_trainer_assignments_template; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_trainer_assignments_template ON public.trainer_plan_assignments USING btree (template_id);


--
-- Name: idx_trainer_assignments_trainer; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_trainer_assignments_trainer ON public.trainer_plan_assignments USING btree (trainer_id, sent_at DESC);


--
-- Name: idx_trainer_days_template; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_trainer_days_template ON public.trainer_plan_days USING btree (template_id, order_index);


--
-- Name: idx_trainer_exercises_day; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_trainer_exercises_day ON public.trainer_plan_exercises USING btree (trainer_plan_day_id, order_index);


--
-- Name: idx_trainer_exercises_exercise; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_trainer_exercises_exercise ON public.trainer_plan_exercises USING btree (exercise_id);


--
-- Name: idx_trainer_exercises_substitute; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_trainer_exercises_substitute ON public.trainer_plan_exercises USING btree (substitute_exercise_id) WHERE (substitute_exercise_id IS NOT NULL);


--
-- Name: idx_trainer_templates_owner; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_trainer_templates_owner ON public.trainer_plan_templates USING btree (trainer_id, updated_at DESC);


--
-- Name: idx_training_day_exercises_exercise; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_training_day_exercises_exercise ON public.training_day_exercises USING btree (exercise_id);


--
-- Name: idx_training_day_exercises_substitute; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_training_day_exercises_substitute ON public.training_day_exercises USING btree (substitute_exercise_id) WHERE (substitute_exercise_id IS NOT NULL);


--
-- Name: idx_training_days_plan; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_training_days_plan ON public.training_days USING btree (training_plan_id, order_index);


--
-- Name: idx_training_exercises_day; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_training_exercises_day ON public.training_day_exercises USING btree (training_day_id, order_index);


--
-- Name: idx_training_plans_user_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_training_plans_user_status ON public.training_plans USING btree (user_id, status);


--
-- Name: idx_training_session_exercises_prescription; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_training_session_exercises_prescription ON public.training_session_exercises USING btree (training_day_exercise_id);


--
-- Name: idx_training_session_exercises_session; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_training_session_exercises_session ON public.training_session_exercises USING btree (training_session_id);


--
-- Name: idx_training_sessions_day; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_training_sessions_day ON public.training_sessions USING btree (training_day_id);


--
-- Name: idx_training_sessions_plan; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_training_sessions_plan ON public.training_sessions USING btree (training_plan_id, status);


--
-- Name: idx_training_sessions_user_completed; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_training_sessions_user_completed ON public.training_sessions USING btree (user_id, completed_at DESC) WHERE (status = 'completed'::text);


--
-- Name: loja_acessos_acessado_em_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX loja_acessos_acessado_em_idx ON public.loja_acessos USING btree (acessado_em DESC);


--
-- Name: loja_acessos_origem_campanha_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX loja_acessos_origem_campanha_idx ON public.loja_acessos USING btree (utm_source, utm_campaign, acessado_em DESC);


--
-- Name: loja_acessos_user_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX loja_acessos_user_idx ON public.loja_acessos USING btree (user_id, acessado_em DESC) WHERE (user_id IS NOT NULL);


--
-- Name: loja_eventos_nome_data_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX loja_eventos_nome_data_idx ON public.loja_eventos USING btree (event_name, ocorrido_em DESC);


--
-- Name: loja_eventos_pedido_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX loja_eventos_pedido_idx ON public.loja_eventos USING btree (pedido_id) WHERE (pedido_id IS NOT NULL);


--
-- Name: loja_eventos_produto_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX loja_eventos_produto_idx ON public.loja_eventos USING btree (produto_id, ocorrido_em DESC) WHERE (produto_id IS NOT NULL);


--
-- Name: loja_eventos_purchase_pedido_key; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX loja_eventos_purchase_pedido_key ON public.loja_eventos USING btree (pedido_id, event_name) WHERE ((pedido_id IS NOT NULL) AND (event_name = 'purchase'::text));


--
-- Name: loja_eventos_sessao_data_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX loja_eventos_sessao_data_idx ON public.loja_eventos USING btree (sessao_id, ocorrido_em DESC) WHERE (sessao_id IS NOT NULL);


--
-- Name: marketing_ai_contents_queue_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_ai_contents_queue_idx ON public.marketing_contents USING btree (status, planned_at) WHERE (origin = 'AI'::text);


--
-- Name: marketing_ai_usage_allocations_card_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_ai_usage_allocations_card_idx ON public.marketing_ai_usage_allocations USING btree (card_id);


--
-- Name: marketing_ai_usage_allocations_content_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_ai_usage_allocations_content_idx ON public.marketing_ai_usage_allocations USING btree (content_id);


--
-- Name: marketing_ai_usage_allocations_unique_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX marketing_ai_usage_allocations_unique_idx ON public.marketing_ai_usage_allocations USING btree (usage_id, content_id, COALESCE(card_id, '00000000-0000-0000-0000-000000000000'::uuid), allocation_type);


--
-- Name: marketing_ai_usage_batch_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_ai_usage_batch_idx ON public.marketing_ai_usage USING btree (generation_batch_id);


--
-- Name: marketing_ai_usage_card_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_ai_usage_card_idx ON public.marketing_ai_usage USING btree (card_id);


--
-- Name: marketing_ai_usage_content_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_ai_usage_content_idx ON public.marketing_ai_usage USING btree (content_id, card_id, created_at DESC);


--
-- Name: marketing_ai_usage_job_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_ai_usage_job_idx ON public.marketing_ai_usage USING btree (generation_job_id);


--
-- Name: marketing_ai_usage_month_status_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_ai_usage_month_status_idx ON public.marketing_ai_usage USING btree (cycle_month, status);


--
-- Name: marketing_audit_entity_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_audit_entity_idx ON public.marketing_audit_logs USING btree (entity_type, entity_id, created_at DESC);


--
-- Name: marketing_comments_media_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_comments_media_idx ON public.marketing_comments USING btree (instagram_media_id, commented_at DESC);


--
-- Name: marketing_content_radar_fresh_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_content_radar_fresh_idx ON public.marketing_content_radar USING btree (researched_at DESC);


--
-- Name: marketing_contents_campaign_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_contents_campaign_idx ON public.marketing_contents USING btree (campaign_id);


--
-- Name: marketing_contents_due_publication_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_contents_due_publication_idx ON public.marketing_contents USING btree (planned_at) WHERE ((status = 'SCHEDULED'::public.marketing_content_status) AND (instagram_media_id IS NULL));


--
-- Name: marketing_contents_status_planned_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_contents_status_planned_idx ON public.marketing_contents USING btree (status, planned_at);


--
-- Name: marketing_engagement_date_status_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_engagement_date_status_idx ON public.marketing_engagement_suggestions USING btree (suggestion_date, status);


--
-- Name: marketing_generation_jobs_queue_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_generation_jobs_queue_idx ON public.marketing_generation_jobs USING btree (status, available_at, created_at);


--
-- Name: marketing_history_content_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_history_content_idx ON public.marketing_edit_history USING btree (content_id, created_at DESC);


--
-- Name: marketing_instagram_posts_account_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_instagram_posts_account_idx ON public.marketing_instagram_posts USING btree (account_id);


--
-- Name: marketing_instagram_posts_account_posted_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_instagram_posts_account_posted_idx ON public.marketing_instagram_posts USING btree (account_id, posted_at DESC);


--
-- Name: marketing_instagram_posts_content_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_instagram_posts_content_idx ON public.marketing_instagram_posts USING btree (content_id);


--
-- Name: marketing_metrics_account_captured_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_metrics_account_captured_idx ON public.marketing_metrics USING btree (account_id, captured_at DESC);


--
-- Name: marketing_metrics_media_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_metrics_media_idx ON public.marketing_metrics USING btree (instagram_media_id, captured_at DESC);


--
-- Name: marketing_product_assets_lookup_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_product_assets_lookup_idx ON public.marketing_product_assets USING btree (product_key, verification_status);


--
-- Name: marketing_publish_attempts_idempotency_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX marketing_publish_attempts_idempotency_idx ON public.marketing_publish_attempts USING btree (idempotency_key) WHERE (idempotency_key IS NOT NULL);


--
-- Name: marketing_replies_comment_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_replies_comment_idx ON public.marketing_suggested_replies USING btree (comment_id);


--
-- Name: marketing_sync_runs_account_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_sync_runs_account_idx ON public.marketing_sync_runs USING btree (account_id);


--
-- Name: marketing_sync_runs_started_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX marketing_sync_runs_started_idx ON public.marketing_sync_runs USING btree (started_at DESC);


--
-- Name: meta_capi_entregas_pendentes_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX meta_capi_entregas_pendentes_idx ON public.meta_capi_entregas USING btree (status, atualizado_em) WHERE (status = ANY (ARRAY['pending'::text, 'waiting_configuration'::text, 'error'::text]));


--
-- Name: native_push_tokens_user_active_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX native_push_tokens_user_active_idx ON public.native_push_tokens USING btree (user_id) WHERE ativo;


--
-- Name: notification_inbox_user_unread_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX notification_inbox_user_unread_idx ON public.notification_inbox USING btree (user_id, criada_em DESC) WHERE (lida_em IS NULL);


--
-- Name: notification_schedules_due_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX notification_schedules_due_idx ON public.notification_schedules USING btree (ativa, tipo, agendada_para, dia_semana, hora);


--
-- Name: pedidos_agenda_plano_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX pedidos_agenda_plano_idx ON public.pedidos USING btree (entrega_prevista, status) WHERE (plano_id IS NOT NULL);


--
-- Name: pedidos_analytics_sessao_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX pedidos_analytics_sessao_idx ON public.pedidos USING btree (analytics_sessao_id) WHERE (analytics_sessao_id IS NOT NULL);


--
-- Name: pedidos_entrega_confirmada_por_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX pedidos_entrega_confirmada_por_idx ON public.pedidos USING btree (entrega_confirmada_por) WHERE (entrega_confirmada_por IS NOT NULL);


--
-- Name: pedidos_entrega_operacional_data_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX pedidos_entrega_operacional_data_idx ON public.pedidos USING btree (status_entrega_operacional, entrega_prevista, criado_em) WHERE ((cancelado_admin_em IS NULL) AND (NOT somente_planos));


--
-- Name: pedidos_entregador_status_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX pedidos_entregador_status_idx ON public.pedidos USING btree (entregador_id, status, criado_em DESC) WHERE (entregador_id IS NOT NULL);


--
-- Name: pedidos_entregue_em_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX pedidos_entregue_em_idx ON public.pedidos USING btree (entregue_em DESC) WHERE (entregue_em IS NOT NULL);


--
-- Name: pedidos_fila_operacional_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX pedidos_fila_operacional_idx ON public.pedidos USING btree (criado_em DESC) WHERE (cancelado_admin_em IS NULL);


--
-- Name: pedidos_origem_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX pedidos_origem_idx ON public.pedidos USING btree (pedido_origem_id) WHERE (pedido_origem_id IS NOT NULL);


--
-- Name: pedidos_pagamento_operacional_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX pedidos_pagamento_operacional_idx ON public.pedidos USING btree (status_pagamento_operacional, criado_em DESC);


--
-- Name: plano_nutri_ai_usage_requisicao_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX plano_nutri_ai_usage_requisicao_idx ON public.plano_nutri_ai_usage USING btree (requisicao_id);


--
-- Name: plano_nutri_ai_usage_user_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX plano_nutri_ai_usage_user_idx ON public.plano_nutri_ai_usage USING btree (user_id, created_at DESC);


--
-- Name: plano_nutri_ai_usage_week_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX plano_nutri_ai_usage_week_idx ON public.plano_nutri_ai_usage USING btree (week_start, status, generation_source);


--
-- Name: planos_gerados_requisicao_unique; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX planos_gerados_requisicao_unique ON public.planos_gerados USING btree (requisicao_id);


--
-- Name: planos_gerados_user_data_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX planos_gerados_user_data_idx ON public.planos_gerados USING btree (user_id, data_plano DESC);


--
-- Name: planos_historico_ator_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX planos_historico_ator_idx ON public.planos_marmitas_historico USING btree (ator_id);


--
-- Name: planos_historico_entrega_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX planos_historico_entrega_idx ON public.planos_marmitas_historico USING btree (pedido_entrega_id);


--
-- Name: planos_historico_plano_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX planos_historico_plano_idx ON public.planos_marmitas_historico USING btree (plano_id, criado_em);


--
-- Name: planos_marmitas_cliente_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX planos_marmitas_cliente_idx ON public.planos_marmitas USING btree (cliente_id, criado_em DESC);


--
-- Name: planos_marmitas_pedido_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX planos_marmitas_pedido_idx ON public.planos_marmitas USING btree (pedido_id);


--
-- Name: planos_marmitas_produto_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX planos_marmitas_produto_idx ON public.planos_marmitas USING btree (produto_id);


--
-- Name: planos_requisicoes_user_status_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX planos_requisicoes_user_status_idx ON public.planos_requisicoes USING btree (user_id, status, criado_em DESC);


--
-- Name: premium_audit_created_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_audit_created_idx ON public.premium_audit USING btree (created_at DESC);


--
-- Name: premium_audit_entity_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_audit_entity_idx ON public.premium_audit USING btree (entity, entity_id, created_at DESC);


--
-- Name: premium_checkouts_plan_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_checkouts_plan_idx ON public.premium_checkouts USING btree (plan_id);


--
-- Name: premium_checkouts_user_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_checkouts_user_idx ON public.premium_checkouts USING btree (user_id, created_at DESC);


--
-- Name: premium_email_outbox_partner_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_email_outbox_partner_idx ON public.premium_email_outbox USING btree (partner_id);


--
-- Name: premium_email_outbox_status_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_email_outbox_status_idx ON public.premium_email_outbox USING btree (status, created_at);


--
-- Name: premium_grants_actor_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_grants_actor_idx ON public.premium_grants USING btree (actor_id);


--
-- Name: premium_grants_order_once_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX premium_grants_order_once_idx ON public.premium_grants USING btree (source_id) WHERE (source_type = 'PURCHASE_REWARD'::text);


--
-- Name: premium_grants_partner_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_grants_partner_idx ON public.premium_grants USING btree (partner_id);


--
-- Name: premium_grants_payment_once_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX premium_grants_payment_once_idx ON public.premium_grants USING btree (source_id) WHERE (source_type = 'SUBSCRIPTION'::text);


--
-- Name: premium_grants_plan_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_grants_plan_idx ON public.premium_grants USING btree (plan_id);


--
-- Name: premium_grants_user_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_grants_user_idx ON public.premium_grants USING btree (user_id, created_at DESC);


--
-- Name: premium_import_batches_creator_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_import_batches_creator_idx ON public.premium_import_batches USING btree (created_by);


--
-- Name: premium_import_batches_partner_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_import_batches_partner_idx ON public.premium_import_batches USING btree (partner_id, created_at DESC);


--
-- Name: premium_import_batches_plan_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_import_batches_plan_idx ON public.premium_import_batches USING btree (plan_id);


--
-- Name: premium_import_rows_batch_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_import_rows_batch_idx ON public.premium_import_rows USING btree (batch_id, status);


--
-- Name: premium_import_rows_email_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_import_rows_email_idx ON public.premium_import_rows USING btree (normalized_email);


--
-- Name: premium_partners_plan_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_partners_plan_idx ON public.premium_partners USING btree (plan_id);


--
-- Name: premium_payment_events_checkout_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_payment_events_checkout_idx ON public.premium_payment_events USING btree (checkout_id, received_at DESC);


--
-- Name: premium_pending_batch_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_pending_batch_idx ON public.premium_pending_benefits USING btree (import_batch_id);


--
-- Name: premium_pending_email_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_pending_email_idx ON public.premium_pending_benefits USING btree (normalized_email, status);


--
-- Name: premium_pending_partner_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_pending_partner_idx ON public.premium_pending_benefits USING btree (partner_id);


--
-- Name: premium_pending_plan_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_pending_plan_idx ON public.premium_pending_benefits USING btree (plan_id);


--
-- Name: premium_resource_periods_access_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_resource_periods_access_idx ON public.premium_resource_periods USING btree (user_id, resource, expires_at);


--
-- Name: premium_settings_plan_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_settings_plan_idx ON public.premium_settings USING btree (purchase_plan_id);


--
-- Name: premium_settings_transition_plan_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_settings_transition_plan_idx ON public.premium_settings USING btree (transition_plan_id);


--
-- Name: premium_usage_type_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_usage_type_idx ON public.premium_usage_events USING btree (event_type, created_at DESC);


--
-- Name: premium_usage_user_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX premium_usage_user_idx ON public.premium_usage_events USING btree (user_id, created_at DESC);


--
-- Name: produtos_imagens_backup_produto_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX produtos_imagens_backup_produto_idx ON public.produtos_imagens_backup USING btree (produto_id, criado_em DESC);


--
-- Name: push_subscriptions_user_active_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX push_subscriptions_user_active_idx ON public.push_subscriptions USING btree (user_id) WHERE ativo;


--
-- Name: planos_marmitas a0_ativar_plano_voucher_operacional; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER a0_ativar_plano_voucher_operacional BEFORE INSERT ON public.planos_marmitas FOR EACH ROW EXECUTE FUNCTION public.ativar_plano_voucher_operacional();


--
-- Name: pedidos a0_normalizar_voucher_operacional; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER a0_normalizar_voucher_operacional BEFORE INSERT ON public.pedidos FOR EACH ROW EXECUTE FUNCTION public.normalizar_voucher_operacional();


--
-- Name: pedidos aa_proteger_pedido_plano; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER aa_proteger_pedido_plano BEFORE INSERT OR UPDATE ON public.pedidos FOR EACH ROW EXECUTE FUNCTION public.proteger_pedido_plano();


--
-- Name: pedidos ab_baixar_estoque_plano; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER ab_baixar_estoque_plano BEFORE UPDATE OF status ON public.pedidos FOR EACH ROW EXECUTE FUNCTION public.baixar_estoque_entrega_plano();


--
-- Name: pedidos ac_gerenciar_reserva_pagamento_kit; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER ac_gerenciar_reserva_pagamento_kit BEFORE UPDATE OF pagamento_status, status ON public.pedidos FOR EACH ROW EXECUTE FUNCTION public.gerenciar_reserva_pagamento_kit();


--
-- Name: pedidos ad_reservar_estoque_entrega_voucher; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER ad_reservar_estoque_entrega_voucher AFTER INSERT ON public.pedidos FOR EACH ROW EXECUTE FUNCTION public.reservar_estoque_entrega_voucher();


--
-- Name: pedidos az_completar_uf_endereco_pedido; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER az_completar_uf_endereco_pedido BEFORE INSERT OR UPDATE OF endereco_entrega ON public.pedidos FOR EACH ROW EXECUTE FUNCTION public.completar_uf_endereco_pedido();


--
-- Name: perfis_clientes canonicalizar_regiao_perfil_trigger; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER canonicalizar_regiao_perfil_trigger BEFORE INSERT OR UPDATE OF regiao_df, endereco_uf ON public.perfis_clientes FOR EACH ROW EXECUTE FUNCTION public.canonicalizar_regiao_perfil();


--
-- Name: creditos_pagamento creditos_pagamento_normalizar_trigger; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER creditos_pagamento_normalizar_trigger BEFORE INSERT OR UPDATE ON public.creditos_pagamento FOR EACH ROW EXECUTE FUNCTION public.normalizar_credito_pagamento();


--
-- Name: documentos_fiscais documentos_fiscais_registrar_criacao; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER documentos_fiscais_registrar_criacao AFTER INSERT ON public.documentos_fiscais FOR EACH ROW EXECUTE FUNCTION private.registrar_criacao_documento_fiscal();


--
-- Name: empresas empresas_atualizar_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER empresas_atualizar_updated_at BEFORE UPDATE ON public.empresas FOR EACH ROW EXECUTE FUNCTION public.atualizar_updated_at_empresa();


--
-- Name: loja_eventos loja_eventos_despachar_purchase_meta; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER loja_eventos_despachar_purchase_meta AFTER INSERT ON public.loja_eventos FOR EACH ROW EXECUTE FUNCTION private.despachar_purchase_meta();


--
-- Name: marketing_contents marketing_contents_capture_history; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER marketing_contents_capture_history AFTER UPDATE ON public.marketing_contents FOR EACH ROW EXECUTE FUNCTION public.marketing_capture_content_history();


--
-- Name: marketing_contents marketing_contents_validate_transition; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER marketing_contents_validate_transition BEFORE UPDATE ON public.marketing_contents FOR EACH ROW EXECUTE FUNCTION public.marketing_validate_content_transition();


--
-- Name: notification_schedules notification_schedule_touch; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER notification_schedule_touch BEFORE UPDATE ON public.notification_schedules FOR EACH ROW EXECUTE FUNCTION public.touch_notification_schedule();


--
-- Name: pedidos pedidos_enfileirar_documento_fiscal; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER pedidos_enfileirar_documento_fiscal AFTER INSERT OR UPDATE OF pagamento_status ON public.pedidos FOR EACH ROW EXECUTE FUNCTION private.enfileirar_documento_fiscal_automatico();


--
-- Name: pedidos pedidos_normalizar_financeiro_online; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER pedidos_normalizar_financeiro_online BEFORE INSERT ON public.pedidos FOR EACH ROW EXECUTE FUNCTION public.normalizar_financeiro_pedido_online();


--
-- Name: pedidos pedidos_notificar_admin_insert; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER pedidos_notificar_admin_insert AFTER INSERT ON public.pedidos FOR EACH ROW EXECUTE FUNCTION private.notificar_novo_pedido_admin();


--
-- Name: pedidos pedidos_registrar_purchase_analytics; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER pedidos_registrar_purchase_analytics AFTER INSERT OR UPDATE OF pagamento_status ON public.pedidos FOR EACH ROW EXECUTE FUNCTION private.registrar_purchase_analytics();


--
-- Name: pedidos planos_saldo_pagamento; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER planos_saldo_pagamento AFTER UPDATE OF status, pagamento_status ON public.pedidos FOR EACH ROW EXECUTE FUNCTION public.atualizar_saldo_status_plano();


--
-- Name: premium_partners premium_partners_audit; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER premium_partners_audit BEFORE INSERT OR UPDATE ON public.premium_partners FOR EACH ROW EXECUTE FUNCTION public.premium_record_change();


--
-- Name: premium_plans premium_plans_audit; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER premium_plans_audit BEFORE INSERT OR UPDATE ON public.premium_plans FOR EACH ROW EXECUTE FUNCTION public.premium_record_change();


--
-- Name: premium_settings premium_settings_audit; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER premium_settings_audit BEFORE INSERT OR UPDATE ON public.premium_settings FOR EACH ROW EXECUTE FUNCTION public.premium_record_change();


--
-- Name: app_config set_app_config_atualizado_em; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER set_app_config_atualizado_em BEFORE UPDATE ON public.app_config FOR EACH ROW EXECUTE FUNCTION public.set_atualizado_em();


--
-- Name: planos_gerados set_planos_gerados_atualizado_em; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER set_planos_gerados_atualizado_em BEFORE UPDATE ON public.planos_gerados FOR EACH ROW EXECUTE FUNCTION public.set_atualizado_em();


--
-- Name: planos_requisicoes set_planos_requisicoes_atualizado_em; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER set_planos_requisicoes_atualizado_em BEFORE UPDATE ON public.planos_requisicoes FOR EACH ROW EXECUTE FUNCTION public.set_atualizado_em();


--
-- Name: financeiro_categorias trg_financeiro_categorias_atualizado_em; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_financeiro_categorias_atualizado_em BEFORE UPDATE ON public.financeiro_categorias FOR EACH ROW EXECUTE FUNCTION public.financeiro_atualizar_timestamp();


--
-- Name: financeiro_centros_custo trg_financeiro_centros_custo_atualizado_em; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_financeiro_centros_custo_atualizado_em BEFORE UPDATE ON public.financeiro_centros_custo FOR EACH ROW EXECUTE FUNCTION public.financeiro_atualizar_timestamp();


--
-- Name: financeiro_fornecedores trg_financeiro_fornecedores_atualizado_em; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_financeiro_fornecedores_atualizado_em BEFORE UPDATE ON public.financeiro_fornecedores FOR EACH ROW EXECUTE FUNCTION public.financeiro_atualizar_timestamp();


--
-- Name: financeiro_lancamentos trg_financeiro_lancamentos_atualizado_em; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_financeiro_lancamentos_atualizado_em BEFORE UPDATE ON public.financeiro_lancamentos FOR EACH ROW EXECUTE FUNCTION public.financeiro_atualizar_timestamp();


--
-- Name: financeiro_parcelas trg_financeiro_parcelas_atualizado_em; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_financeiro_parcelas_atualizado_em BEFORE UPDATE ON public.financeiro_parcelas FOR EACH ROW EXECUTE FUNCTION public.financeiro_atualizar_timestamp();


--
-- Name: financeiro_parcelas trg_financeiro_parcelas_sincronizar; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_financeiro_parcelas_sincronizar AFTER INSERT OR DELETE OR UPDATE OF status, data_pagamento ON public.financeiro_parcelas FOR EACH ROW EXECUTE FUNCTION public.financeiro_sincronizar_status_lancamento();


--
-- Name: pedidos trg_pedidos_auditar_entrega; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_pedidos_auditar_entrega AFTER UPDATE OF status, entregador_id ON public.pedidos FOR EACH ROW EXECUTE FUNCTION public.auditar_pedido_entrega();


--
-- Name: pedidos trg_pedidos_preparar_codigo_entrega; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_pedidos_preparar_codigo_entrega BEFORE UPDATE OF status ON public.pedidos FOR EACH ROW EXECUTE FUNCTION public.preparar_codigo_status_entrega();


--
-- Name: pedidos trg_pedidos_registrar_pago_em; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_pedidos_registrar_pago_em BEFORE INSERT OR UPDATE OF pagamento_status ON public.pedidos FOR EACH ROW EXECUTE FUNCTION public.registrar_data_pagamento_pedido();


--
-- Name: pedidos trg_pedidos_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_pedidos_updated_at BEFORE UPDATE ON public.pedidos FOR EACH ROW EXECUTE FUNCTION public.update_pedidos_updated_at();


--
-- Name: user_profiles trg_user_profiles_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_user_profiles_updated_at BEFORE UPDATE ON public.user_profiles FOR EACH ROW EXECUTE FUNCTION public.update_user_profiles_updated_at();


--
-- Name: app_config validar_config_planos; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER validar_config_planos BEFORE INSERT OR UPDATE ON public.app_config FOR EACH ROW EXECUTE FUNCTION public.validar_config_planos();


--
-- Name: pedidos validar_estoque_itens_pedido_trigger; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER validar_estoque_itens_pedido_trigger BEFORE INSERT OR UPDATE OF itens ON public.pedidos FOR EACH ROW EXECUTE FUNCTION public.validar_estoque_itens_pedido();


--
-- Name: produtos validar_limites_estoque_produto_trigger; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER validar_limites_estoque_produto_trigger BEFORE INSERT OR UPDATE OF estoque, estoque_reservado ON public.produtos FOR EACH ROW EXECUTE FUNCTION public.validar_limites_estoque_produto();


--
-- Name: produtos validar_produto_plano_trigger; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER validar_produto_plano_trigger BEFORE INSERT OR UPDATE ON public.produtos FOR EACH ROW EXECUTE FUNCTION public.validar_produto_plano();


--
-- Name: admin_usuario_roles admin_usuario_roles_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.admin_usuario_roles
    ADD CONSTRAINT admin_usuario_roles_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: app_config app_config_empresa_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.app_config
    ADD CONSTRAINT app_config_empresa_id_fkey FOREIGN KEY (empresa_id) REFERENCES public.empresas(id) ON DELETE RESTRICT;


--
-- Name: canais_loja canais_loja_empresa_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.canais_loja
    ADD CONSTRAINT canais_loja_empresa_id_fkey FOREIGN KEY (empresa_id) REFERENCES public.empresas(id) ON DELETE RESTRICT;


--
-- Name: compras_insumos compras_insumos_insumo_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.compras_insumos
    ADD CONSTRAINT compras_insumos_insumo_id_fkey FOREIGN KEY (insumo_id) REFERENCES public.insumos(id);


--
-- Name: creditos_pagamento_movimentos creditos_pagamento_movimentos_credito_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.creditos_pagamento_movimentos
    ADD CONSTRAINT creditos_pagamento_movimentos_credito_id_fkey FOREIGN KEY (credito_id) REFERENCES public.creditos_pagamento(id);


--
-- Name: creditos_pagamento_movimentos creditos_pagamento_movimentos_pedido_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.creditos_pagamento_movimentos
    ADD CONSTRAINT creditos_pagamento_movimentos_pedido_id_fkey FOREIGN KEY (pedido_id) REFERENCES public.pedidos(id);


--
-- Name: cupons_desconto cupons_desconto_cliente_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cupons_desconto
    ADD CONSTRAINT cupons_desconto_cliente_id_fkey FOREIGN KEY (cliente_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: diario_dieta diario_dieta_cliente_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.diario_dieta
    ADD CONSTRAINT diario_dieta_cliente_id_fkey FOREIGN KEY (cliente_id) REFERENCES auth.users(id);


--
-- Name: documentos_fiscais documentos_fiscais_configuracao_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.documentos_fiscais
    ADD CONSTRAINT documentos_fiscais_configuracao_id_fkey FOREIGN KEY (configuracao_id) REFERENCES public.fiscal_configuracoes(id) ON DELETE RESTRICT;


--
-- Name: documentos_fiscais documentos_fiscais_empresa_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.documentos_fiscais
    ADD CONSTRAINT documentos_fiscais_empresa_id_fkey FOREIGN KEY (empresa_id) REFERENCES public.empresas(id) ON DELETE RESTRICT;


--
-- Name: documentos_fiscais documentos_fiscais_pedido_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.documentos_fiscais
    ADD CONSTRAINT documentos_fiscais_pedido_id_fkey FOREIGN KEY (pedido_id) REFERENCES public.pedidos(id) ON DELETE RESTRICT;


--
-- Name: documentos_fiscais documentos_fiscais_solicitado_por_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.documentos_fiscais
    ADD CONSTRAINT documentos_fiscais_solicitado_por_fkey FOREIGN KEY (solicitado_por) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: empresa_auditoria empresa_auditoria_administrador_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.empresa_auditoria
    ADD CONSTRAINT empresa_auditoria_administrador_id_fkey FOREIGN KEY (administrador_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: empresa_auditoria empresa_auditoria_empresa_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.empresa_auditoria
    ADD CONSTRAINT empresa_auditoria_empresa_id_fkey FOREIGN KEY (empresa_id) REFERENCES public.empresas(id) ON DELETE RESTRICT;


--
-- Name: entregas_historico entregas_historico_ator_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.entregas_historico
    ADD CONSTRAINT entregas_historico_ator_id_fkey FOREIGN KEY (ator_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: entregas_historico entregas_historico_entregador_anterior_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.entregas_historico
    ADD CONSTRAINT entregas_historico_entregador_anterior_id_fkey FOREIGN KEY (entregador_anterior_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: entregas_historico entregas_historico_entregador_novo_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.entregas_historico
    ADD CONSTRAINT entregas_historico_entregador_novo_id_fkey FOREIGN KEY (entregador_novo_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: entregas_historico entregas_historico_pedido_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.entregas_historico
    ADD CONSTRAINT entregas_historico_pedido_id_fkey FOREIGN KEY (pedido_id) REFERENCES public.pedidos(id) ON DELETE RESTRICT;


--
-- Name: estoque_reservas_kit estoque_reservas_kit_pedido_entrega_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.estoque_reservas_kit
    ADD CONSTRAINT estoque_reservas_kit_pedido_entrega_id_fkey FOREIGN KEY (pedido_entrega_id) REFERENCES public.pedidos(id);


--
-- Name: estoque_reservas_kit estoque_reservas_kit_pedido_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.estoque_reservas_kit
    ADD CONSTRAINT estoque_reservas_kit_pedido_id_fkey FOREIGN KEY (pedido_id) REFERENCES public.pedidos(id);


--
-- Name: estoque_reservas_kit estoque_reservas_kit_produto_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.estoque_reservas_kit
    ADD CONSTRAINT estoque_reservas_kit_produto_id_fkey FOREIGN KEY (produto_id) REFERENCES public.produtos(id);


--
-- Name: exercise_substitutions exercise_substitutions_exercise_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exercise_substitutions
    ADD CONSTRAINT exercise_substitutions_exercise_id_fkey FOREIGN KEY (exercise_id) REFERENCES public.exercise_catalog(id) ON DELETE CASCADE;


--
-- Name: exercise_substitutions exercise_substitutions_substitute_exercise_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exercise_substitutions
    ADD CONSTRAINT exercise_substitutions_substitute_exercise_id_fkey FOREIGN KEY (substitute_exercise_id) REFERENCES public.exercise_catalog(id) ON DELETE CASCADE;


--
-- Name: financeiro_lancamentos financeiro_lancamentos_categoria_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financeiro_lancamentos
    ADD CONSTRAINT financeiro_lancamentos_categoria_id_fkey FOREIGN KEY (categoria_id) REFERENCES public.financeiro_categorias(id) ON DELETE RESTRICT;


--
-- Name: financeiro_lancamentos financeiro_lancamentos_centro_custo_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financeiro_lancamentos
    ADD CONSTRAINT financeiro_lancamentos_centro_custo_id_fkey FOREIGN KEY (centro_custo_id) REFERENCES public.financeiro_centros_custo(id) ON DELETE RESTRICT;


--
-- Name: financeiro_lancamentos financeiro_lancamentos_criado_por_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financeiro_lancamentos
    ADD CONSTRAINT financeiro_lancamentos_criado_por_fkey FOREIGN KEY (criado_por) REFERENCES auth.users(id) ON DELETE RESTRICT;


--
-- Name: financeiro_lancamentos financeiro_lancamentos_fornecedor_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financeiro_lancamentos
    ADD CONSTRAINT financeiro_lancamentos_fornecedor_id_fkey FOREIGN KEY (fornecedor_id) REFERENCES public.financeiro_fornecedores(id) ON DELETE RESTRICT;


--
-- Name: financeiro_lancamentos financeiro_lancamentos_insumo_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financeiro_lancamentos
    ADD CONSTRAINT financeiro_lancamentos_insumo_id_fkey FOREIGN KEY (insumo_id) REFERENCES public.insumos(id) ON DELETE SET NULL;


--
-- Name: financeiro_parcelas financeiro_parcelas_lancamento_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financeiro_parcelas
    ADD CONSTRAINT financeiro_parcelas_lancamento_id_fkey FOREIGN KEY (lancamento_id) REFERENCES public.financeiro_lancamentos(id) ON DELETE RESTRICT;


--
-- Name: financeiro_parcelas financeiro_parcelas_pago_por_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financeiro_parcelas
    ADD CONSTRAINT financeiro_parcelas_pago_por_fkey FOREIGN KEY (pago_por) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: fiscal_configuracoes fiscal_configuracoes_atualizado_por_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fiscal_configuracoes
    ADD CONSTRAINT fiscal_configuracoes_atualizado_por_fkey FOREIGN KEY (atualizado_por) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: fiscal_configuracoes fiscal_configuracoes_empresa_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fiscal_configuracoes
    ADD CONSTRAINT fiscal_configuracoes_empresa_id_fkey FOREIGN KEY (empresa_id) REFERENCES public.empresas(id) ON DELETE RESTRICT;


--
-- Name: fiscal_eventos fiscal_eventos_ator_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fiscal_eventos
    ADD CONSTRAINT fiscal_eventos_ator_id_fkey FOREIGN KEY (ator_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: fiscal_eventos fiscal_eventos_documento_fiscal_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fiscal_eventos
    ADD CONSTRAINT fiscal_eventos_documento_fiscal_id_fkey FOREIGN KEY (documento_fiscal_id) REFERENCES public.documentos_fiscais(id) ON DELETE RESTRICT;


--
-- Name: fiscal_webhook_eventos fiscal_webhook_eventos_documento_fiscal_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fiscal_webhook_eventos
    ADD CONSTRAINT fiscal_webhook_eventos_documento_fiscal_id_fkey FOREIGN KEY (documento_fiscal_id) REFERENCES public.documentos_fiscais(id) ON DELETE SET NULL;


--
-- Name: historico_refeicoes historico_refeicoes_cliente_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.historico_refeicoes
    ADD CONSTRAINT historico_refeicoes_cliente_id_fkey FOREIGN KEY (cliente_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: itens_pedido itens_pedido_produto_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.itens_pedido
    ADD CONSTRAINT itens_pedido_produto_id_fkey FOREIGN KEY (produto_id) REFERENCES public.produtos(id);


--
-- Name: loja_acessos loja_acessos_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.loja_acessos
    ADD CONSTRAINT loja_acessos_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: loja_eventos loja_eventos_pedido_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.loja_eventos
    ADD CONSTRAINT loja_eventos_pedido_id_fkey FOREIGN KEY (pedido_id) REFERENCES public.pedidos(id) ON DELETE SET NULL;


--
-- Name: loja_eventos loja_eventos_produto_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.loja_eventos
    ADD CONSTRAINT loja_eventos_produto_id_fkey FOREIGN KEY (produto_id) REFERENCES public.produtos(id) ON DELETE SET NULL;


--
-- Name: loja_eventos loja_eventos_sessao_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.loja_eventos
    ADD CONSTRAINT loja_eventos_sessao_id_fkey FOREIGN KEY (sessao_id) REFERENCES public.loja_acessos(sessao_id) ON DELETE SET NULL;


--
-- Name: loja_eventos loja_eventos_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.loja_eventos
    ADD CONSTRAINT loja_eventos_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: marketing_ai_usage_allocations marketing_ai_usage_allocations_card_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_ai_usage_allocations
    ADD CONSTRAINT marketing_ai_usage_allocations_card_id_fkey FOREIGN KEY (card_id) REFERENCES public.marketing_content_cards(id) ON DELETE CASCADE;


--
-- Name: marketing_ai_usage_allocations marketing_ai_usage_allocations_content_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_ai_usage_allocations
    ADD CONSTRAINT marketing_ai_usage_allocations_content_id_fkey FOREIGN KEY (content_id) REFERENCES public.marketing_contents(id) ON DELETE CASCADE;


--
-- Name: marketing_ai_usage_allocations marketing_ai_usage_allocations_usage_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_ai_usage_allocations
    ADD CONSTRAINT marketing_ai_usage_allocations_usage_id_fkey FOREIGN KEY (usage_id) REFERENCES public.marketing_ai_usage(id) ON DELETE CASCADE;


--
-- Name: marketing_ai_usage marketing_ai_usage_card_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_ai_usage
    ADD CONSTRAINT marketing_ai_usage_card_id_fkey FOREIGN KEY (card_id) REFERENCES public.marketing_content_cards(id) ON DELETE SET NULL;


--
-- Name: marketing_ai_usage marketing_ai_usage_content_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_ai_usage
    ADD CONSTRAINT marketing_ai_usage_content_id_fkey FOREIGN KEY (content_id) REFERENCES public.marketing_contents(id) ON DELETE SET NULL;


--
-- Name: marketing_ai_usage marketing_ai_usage_generation_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_ai_usage
    ADD CONSTRAINT marketing_ai_usage_generation_batch_id_fkey FOREIGN KEY (generation_batch_id) REFERENCES public.marketing_generation_batches(id) ON DELETE SET NULL;


--
-- Name: marketing_ai_usage marketing_ai_usage_generation_job_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_ai_usage
    ADD CONSTRAINT marketing_ai_usage_generation_job_id_fkey FOREIGN KEY (generation_job_id) REFERENCES public.marketing_generation_jobs(id) ON DELETE SET NULL;


--
-- Name: marketing_assets marketing_assets_content_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_assets
    ADD CONSTRAINT marketing_assets_content_id_fkey FOREIGN KEY (content_id) REFERENCES public.marketing_contents(id) ON DELETE CASCADE;


--
-- Name: marketing_assets marketing_assets_generation_job_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_assets
    ADD CONSTRAINT marketing_assets_generation_job_id_fkey FOREIGN KEY (generation_job_id) REFERENCES public.marketing_generation_jobs(id) ON DELETE SET NULL;


--
-- Name: marketing_assets marketing_assets_product_asset_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_assets
    ADD CONSTRAINT marketing_assets_product_asset_id_fkey FOREIGN KEY (product_asset_id) REFERENCES public.marketing_product_assets(id) ON DELETE SET NULL;


--
-- Name: marketing_brand_assets marketing_brand_assets_brand_profile_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_brand_assets
    ADD CONSTRAINT marketing_brand_assets_brand_profile_id_fkey FOREIGN KEY (brand_profile_id) REFERENCES public.marketing_brand_profiles(id) ON DELETE CASCADE;


--
-- Name: marketing_comments marketing_comments_media_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_comments
    ADD CONSTRAINT marketing_comments_media_fkey FOREIGN KEY (instagram_media_id) REFERENCES public.marketing_instagram_posts(instagram_media_id) ON DELETE CASCADE;


--
-- Name: marketing_content_cards marketing_content_cards_asset_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_content_cards
    ADD CONSTRAINT marketing_content_cards_asset_id_fkey FOREIGN KEY (asset_id) REFERENCES public.marketing_assets(id) ON DELETE SET NULL;


--
-- Name: marketing_content_cards marketing_content_cards_content_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_content_cards
    ADD CONSTRAINT marketing_content_cards_content_id_fkey FOREIGN KEY (content_id) REFERENCES public.marketing_contents(id) ON DELETE CASCADE;


--
-- Name: marketing_content_versions marketing_content_versions_content_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_content_versions
    ADD CONSTRAINT marketing_content_versions_content_id_fkey FOREIGN KEY (content_id) REFERENCES public.marketing_contents(id) ON DELETE CASCADE;


--
-- Name: marketing_contents marketing_contents_campaign_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_contents
    ADD CONSTRAINT marketing_contents_campaign_id_fkey FOREIGN KEY (campaign_id) REFERENCES public.marketing_campaigns(id) ON DELETE SET NULL;


--
-- Name: marketing_contents marketing_contents_generation_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_contents
    ADD CONSTRAINT marketing_contents_generation_batch_id_fkey FOREIGN KEY (generation_batch_id) REFERENCES public.marketing_generation_batches(id) ON DELETE SET NULL;


--
-- Name: marketing_edit_history marketing_edit_history_content_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_edit_history
    ADD CONSTRAINT marketing_edit_history_content_id_fkey FOREIGN KEY (content_id) REFERENCES public.marketing_contents(id) ON DELETE CASCADE;


--
-- Name: marketing_generation_jobs marketing_generation_jobs_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_generation_jobs
    ADD CONSTRAINT marketing_generation_jobs_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.marketing_generation_batches(id) ON DELETE CASCADE;


--
-- Name: marketing_generation_jobs marketing_generation_jobs_card_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_generation_jobs
    ADD CONSTRAINT marketing_generation_jobs_card_id_fkey FOREIGN KEY (card_id) REFERENCES public.marketing_content_cards(id) ON DELETE CASCADE;


--
-- Name: marketing_generation_jobs marketing_generation_jobs_content_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_generation_jobs
    ADD CONSTRAINT marketing_generation_jobs_content_id_fkey FOREIGN KEY (content_id) REFERENCES public.marketing_contents(id) ON DELETE CASCADE;


--
-- Name: marketing_instagram_credentials marketing_instagram_credentials_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_instagram_credentials
    ADD CONSTRAINT marketing_instagram_credentials_account_id_fkey FOREIGN KEY (account_id) REFERENCES public.marketing_instagram_accounts(id) ON DELETE CASCADE;


--
-- Name: marketing_instagram_posts marketing_instagram_posts_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_instagram_posts
    ADD CONSTRAINT marketing_instagram_posts_account_id_fkey FOREIGN KEY (account_id) REFERENCES public.marketing_instagram_accounts(id) ON DELETE CASCADE;


--
-- Name: marketing_instagram_posts marketing_instagram_posts_content_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_instagram_posts
    ADD CONSTRAINT marketing_instagram_posts_content_id_fkey FOREIGN KEY (content_id) REFERENCES public.marketing_contents(id) ON DELETE SET NULL;


--
-- Name: marketing_metrics marketing_metrics_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_metrics
    ADD CONSTRAINT marketing_metrics_account_id_fkey FOREIGN KEY (account_id) REFERENCES public.marketing_instagram_accounts(id) ON DELETE CASCADE;


--
-- Name: marketing_metrics marketing_metrics_media_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_metrics
    ADD CONSTRAINT marketing_metrics_media_fkey FOREIGN KEY (instagram_media_id) REFERENCES public.marketing_instagram_posts(instagram_media_id) ON DELETE CASCADE;


--
-- Name: marketing_publish_attempts marketing_publish_attempts_content_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_publish_attempts
    ADD CONSTRAINT marketing_publish_attempts_content_id_fkey FOREIGN KEY (content_id) REFERENCES public.marketing_contents(id) ON DELETE CASCADE;


--
-- Name: marketing_suggested_replies marketing_suggested_replies_comment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_suggested_replies
    ADD CONSTRAINT marketing_suggested_replies_comment_id_fkey FOREIGN KEY (comment_id) REFERENCES public.marketing_comments(id) ON DELETE CASCADE;


--
-- Name: marketing_sync_runs marketing_sync_runs_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.marketing_sync_runs
    ADD CONSTRAINT marketing_sync_runs_account_id_fkey FOREIGN KEY (account_id) REFERENCES public.marketing_instagram_accounts(id) ON DELETE SET NULL;


--
-- Name: meta_capi_entregas meta_capi_entregas_event_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.meta_capi_entregas
    ADD CONSTRAINT meta_capi_entregas_event_id_fkey FOREIGN KEY (event_id) REFERENCES public.loja_eventos(event_id) ON DELETE CASCADE;


--
-- Name: native_push_tokens native_push_tokens_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.native_push_tokens
    ADD CONSTRAINT native_push_tokens_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: notification_deliveries notification_deliveries_pedido_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notification_deliveries
    ADD CONSTRAINT notification_deliveries_pedido_id_fkey FOREIGN KEY (pedido_id) REFERENCES public.pedidos(id) ON DELETE SET NULL;


--
-- Name: notification_deliveries notification_deliveries_schedule_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notification_deliveries
    ADD CONSTRAINT notification_deliveries_schedule_id_fkey FOREIGN KEY (schedule_id) REFERENCES public.notification_schedules(id) ON DELETE SET NULL;


--
-- Name: notification_inbox notification_inbox_pedido_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notification_inbox
    ADD CONSTRAINT notification_inbox_pedido_id_fkey FOREIGN KEY (pedido_id) REFERENCES public.pedidos(id) ON DELETE SET NULL;


--
-- Name: notification_inbox notification_inbox_schedule_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notification_inbox
    ADD CONSTRAINT notification_inbox_schedule_id_fkey FOREIGN KEY (schedule_id) REFERENCES public.notification_schedules(id) ON DELETE SET NULL;


--
-- Name: notification_inbox notification_inbox_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notification_inbox
    ADD CONSTRAINT notification_inbox_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: notification_schedules notification_schedules_criado_por_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notification_schedules
    ADD CONSTRAINT notification_schedules_criado_por_fkey FOREIGN KEY (criado_por) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: pedidos pedidos_analytics_sessao_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pedidos
    ADD CONSTRAINT pedidos_analytics_sessao_id_fkey FOREIGN KEY (analytics_sessao_id) REFERENCES public.loja_acessos(sessao_id) ON DELETE SET NULL;


--
-- Name: pedidos pedidos_cancelado_admin_por_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pedidos
    ADD CONSTRAINT pedidos_cancelado_admin_por_fkey FOREIGN KEY (cancelado_admin_por) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: pedidos pedidos_cliente_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pedidos
    ADD CONSTRAINT pedidos_cliente_id_fkey FOREIGN KEY (cliente_id) REFERENCES auth.users(id);


--
-- Name: pedidos pedidos_credito_pagamento_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pedidos
    ADD CONSTRAINT pedidos_credito_pagamento_id_fkey FOREIGN KEY (credito_pagamento_id) REFERENCES public.creditos_pagamento(id);


--
-- Name: pedidos pedidos_cupom_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pedidos
    ADD CONSTRAINT pedidos_cupom_id_fkey FOREIGN KEY (cupom_id) REFERENCES public.cupons_desconto(id);


--
-- Name: pedidos pedidos_entrega_confirmada_por_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pedidos
    ADD CONSTRAINT pedidos_entrega_confirmada_por_fkey FOREIGN KEY (entrega_confirmada_por) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: pedidos pedidos_entregador_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pedidos
    ADD CONSTRAINT pedidos_entregador_id_fkey FOREIGN KEY (entregador_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: pedidos pedidos_pedido_origem_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pedidos
    ADD CONSTRAINT pedidos_pedido_origem_id_fkey FOREIGN KEY (pedido_origem_id) REFERENCES public.pedidos(id) ON DELETE RESTRICT;


--
-- Name: pedidos pedidos_plano_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pedidos
    ADD CONSTRAINT pedidos_plano_id_fkey FOREIGN KEY (plano_id) REFERENCES public.planos_marmitas(id) ON DELETE RESTRICT;


--
-- Name: perfis_clientes perfis_clientes_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.perfis_clientes
    ADD CONSTRAINT perfis_clientes_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id);


--
-- Name: perfis perfis_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.perfis
    ADD CONSTRAINT perfis_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id);


--
-- Name: plano_nutri_ai_usage plano_nutri_ai_usage_requisicao_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.plano_nutri_ai_usage
    ADD CONSTRAINT plano_nutri_ai_usage_requisicao_id_fkey FOREIGN KEY (requisicao_id) REFERENCES public.planos_requisicoes(id) ON DELETE CASCADE;


--
-- Name: plano_nutri_ai_usage plano_nutri_ai_usage_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.plano_nutri_ai_usage
    ADD CONSTRAINT plano_nutri_ai_usage_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: planos_gerados planos_gerados_requisicao_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.planos_gerados
    ADD CONSTRAINT planos_gerados_requisicao_id_fkey FOREIGN KEY (requisicao_id) REFERENCES public.planos_requisicoes(id) ON DELETE CASCADE;


--
-- Name: planos_gerados planos_gerados_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.planos_gerados
    ADD CONSTRAINT planos_gerados_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: planos_marmitas planos_marmitas_cliente_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.planos_marmitas
    ADD CONSTRAINT planos_marmitas_cliente_id_fkey FOREIGN KEY (cliente_id) REFERENCES auth.users(id) ON DELETE RESTRICT;


--
-- Name: planos_marmitas_historico planos_marmitas_historico_ator_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.planos_marmitas_historico
    ADD CONSTRAINT planos_marmitas_historico_ator_id_fkey FOREIGN KEY (ator_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: planos_marmitas_historico planos_marmitas_historico_pedido_entrega_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.planos_marmitas_historico
    ADD CONSTRAINT planos_marmitas_historico_pedido_entrega_id_fkey FOREIGN KEY (pedido_entrega_id) REFERENCES public.pedidos(id) ON DELETE RESTRICT;


--
-- Name: planos_marmitas_historico planos_marmitas_historico_plano_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.planos_marmitas_historico
    ADD CONSTRAINT planos_marmitas_historico_plano_id_fkey FOREIGN KEY (plano_id) REFERENCES public.planos_marmitas(id) ON DELETE RESTRICT;


--
-- Name: planos_marmitas planos_marmitas_pedido_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.planos_marmitas
    ADD CONSTRAINT planos_marmitas_pedido_id_fkey FOREIGN KEY (pedido_id) REFERENCES public.pedidos(id) ON DELETE RESTRICT;


--
-- Name: planos_marmitas planos_marmitas_produto_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.planos_marmitas
    ADD CONSTRAINT planos_marmitas_produto_id_fkey FOREIGN KEY (produto_id) REFERENCES public.produtos(id) ON DELETE RESTRICT;


--
-- Name: planos_requisicoes planos_requisicoes_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.planos_requisicoes
    ADD CONSTRAINT planos_requisicoes_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: premium_checkouts premium_checkouts_plan_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_checkouts
    ADD CONSTRAINT premium_checkouts_plan_id_fkey FOREIGN KEY (plan_id) REFERENCES public.premium_plans(id);


--
-- Name: premium_checkouts premium_checkouts_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_checkouts
    ADD CONSTRAINT premium_checkouts_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id);


--
-- Name: premium_email_outbox premium_email_outbox_partner_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_email_outbox
    ADD CONSTRAINT premium_email_outbox_partner_id_fkey FOREIGN KEY (partner_id) REFERENCES public.premium_partners(id);


--
-- Name: premium_email_outbox premium_email_outbox_pending_benefit_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_email_outbox
    ADD CONSTRAINT premium_email_outbox_pending_benefit_id_fkey FOREIGN KEY (pending_benefit_id) REFERENCES public.premium_pending_benefits(id);


--
-- Name: premium_email_outbox premium_email_outbox_template_code_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_email_outbox
    ADD CONSTRAINT premium_email_outbox_template_code_fkey FOREIGN KEY (template_code) REFERENCES public.premium_email_templates(code);


--
-- Name: premium_grants premium_grants_actor_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_grants
    ADD CONSTRAINT premium_grants_actor_id_fkey FOREIGN KEY (actor_id) REFERENCES auth.users(id);


--
-- Name: premium_grants premium_grants_partner_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_grants
    ADD CONSTRAINT premium_grants_partner_id_fkey FOREIGN KEY (partner_id) REFERENCES public.premium_partners(id);


--
-- Name: premium_grants premium_grants_plan_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_grants
    ADD CONSTRAINT premium_grants_plan_id_fkey FOREIGN KEY (plan_id) REFERENCES public.premium_plans(id);


--
-- Name: premium_grants premium_grants_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_grants
    ADD CONSTRAINT premium_grants_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id);


--
-- Name: premium_import_batches premium_import_batches_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_import_batches
    ADD CONSTRAINT premium_import_batches_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id);


--
-- Name: premium_import_batches premium_import_batches_partner_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_import_batches
    ADD CONSTRAINT premium_import_batches_partner_id_fkey FOREIGN KEY (partner_id) REFERENCES public.premium_partners(id);


--
-- Name: premium_import_batches premium_import_batches_plan_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_import_batches
    ADD CONSTRAINT premium_import_batches_plan_id_fkey FOREIGN KEY (plan_id) REFERENCES public.premium_plans(id);


--
-- Name: premium_import_rows premium_import_rows_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_import_rows
    ADD CONSTRAINT premium_import_rows_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.premium_import_batches(id);


--
-- Name: premium_import_rows premium_import_rows_grant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_import_rows
    ADD CONSTRAINT premium_import_rows_grant_id_fkey FOREIGN KEY (grant_id) REFERENCES public.premium_grants(id);


--
-- Name: premium_import_rows premium_import_rows_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_import_rows
    ADD CONSTRAINT premium_import_rows_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id);


--
-- Name: premium_partners premium_partners_plan_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_partners
    ADD CONSTRAINT premium_partners_plan_id_fkey FOREIGN KEY (plan_id) REFERENCES public.premium_plans(id);


--
-- Name: premium_payment_events premium_payment_events_checkout_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_payment_events
    ADD CONSTRAINT premium_payment_events_checkout_id_fkey FOREIGN KEY (checkout_id) REFERENCES public.premium_checkouts(id);


--
-- Name: premium_pending_benefits premium_pending_benefits_grant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_pending_benefits
    ADD CONSTRAINT premium_pending_benefits_grant_id_fkey FOREIGN KEY (grant_id) REFERENCES public.premium_grants(id);


--
-- Name: premium_pending_benefits premium_pending_benefits_import_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_pending_benefits
    ADD CONSTRAINT premium_pending_benefits_import_batch_id_fkey FOREIGN KEY (import_batch_id) REFERENCES public.premium_import_batches(id);


--
-- Name: premium_pending_benefits premium_pending_benefits_import_row_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_pending_benefits
    ADD CONSTRAINT premium_pending_benefits_import_row_id_fkey FOREIGN KEY (import_row_id) REFERENCES public.premium_import_rows(id);


--
-- Name: premium_pending_benefits premium_pending_benefits_partner_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_pending_benefits
    ADD CONSTRAINT premium_pending_benefits_partner_id_fkey FOREIGN KEY (partner_id) REFERENCES public.premium_partners(id);


--
-- Name: premium_pending_benefits premium_pending_benefits_plan_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_pending_benefits
    ADD CONSTRAINT premium_pending_benefits_plan_id_fkey FOREIGN KEY (plan_id) REFERENCES public.premium_plans(id);


--
-- Name: premium_pending_benefits premium_pending_benefits_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_pending_benefits
    ADD CONSTRAINT premium_pending_benefits_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id);


--
-- Name: premium_resource_periods premium_resource_periods_grant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_resource_periods
    ADD CONSTRAINT premium_resource_periods_grant_id_fkey FOREIGN KEY (grant_id) REFERENCES public.premium_grants(id);


--
-- Name: premium_resource_periods premium_resource_periods_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_resource_periods
    ADD CONSTRAINT premium_resource_periods_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id);


--
-- Name: premium_settings premium_settings_purchase_plan_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_settings
    ADD CONSTRAINT premium_settings_purchase_plan_id_fkey FOREIGN KEY (purchase_plan_id) REFERENCES public.premium_plans(id);


--
-- Name: premium_settings premium_settings_transition_plan_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_settings
    ADD CONSTRAINT premium_settings_transition_plan_id_fkey FOREIGN KEY (transition_plan_id) REFERENCES public.premium_plans(id);


--
-- Name: premium_usage_events premium_usage_events_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.premium_usage_events
    ADD CONSTRAINT premium_usage_events_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id);


--
-- Name: produtos_imagens_backup produtos_imagens_backup_produto_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.produtos_imagens_backup
    ADD CONSTRAINT produtos_imagens_backup_produto_id_fkey FOREIGN KEY (produto_id) REFERENCES public.produtos(id) ON DELETE RESTRICT;


--
-- Name: produtos_imagens_variantes produtos_imagens_variantes_produto_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.produtos_imagens_variantes
    ADD CONSTRAINT produtos_imagens_variantes_produto_id_fkey FOREIGN KEY (produto_id) REFERENCES public.produtos(id) ON DELETE RESTRICT;


--
-- Name: push_subscriptions push_subscriptions_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.push_subscriptions
    ADD CONSTRAINT push_subscriptions_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: trainer_plan_assignments trainer_plan_assignments_activated_plan_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.trainer_plan_assignments
    ADD CONSTRAINT trainer_plan_assignments_activated_plan_id_fkey FOREIGN KEY (activated_plan_id) REFERENCES public.training_plans(id) ON DELETE SET NULL;


--
-- Name: trainer_plan_assignments trainer_plan_assignments_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.trainer_plan_assignments
    ADD CONSTRAINT trainer_plan_assignments_student_id_fkey FOREIGN KEY (student_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: trainer_plan_assignments trainer_plan_assignments_template_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.trainer_plan_assignments
    ADD CONSTRAINT trainer_plan_assignments_template_id_fkey FOREIGN KEY (template_id) REFERENCES public.trainer_plan_templates(id) ON DELETE CASCADE;


--
-- Name: trainer_plan_assignments trainer_plan_assignments_trainer_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.trainer_plan_assignments
    ADD CONSTRAINT trainer_plan_assignments_trainer_id_fkey FOREIGN KEY (trainer_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: trainer_plan_days trainer_plan_days_template_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.trainer_plan_days
    ADD CONSTRAINT trainer_plan_days_template_id_fkey FOREIGN KEY (template_id) REFERENCES public.trainer_plan_templates(id) ON DELETE CASCADE;


--
-- Name: trainer_plan_exercises trainer_plan_exercises_exercise_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.trainer_plan_exercises
    ADD CONSTRAINT trainer_plan_exercises_exercise_id_fkey FOREIGN KEY (exercise_id) REFERENCES public.exercise_catalog(id);


--
-- Name: trainer_plan_exercises trainer_plan_exercises_substitute_exercise_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.trainer_plan_exercises
    ADD CONSTRAINT trainer_plan_exercises_substitute_exercise_id_fkey FOREIGN KEY (substitute_exercise_id) REFERENCES public.exercise_catalog(id) ON DELETE SET NULL;


--
-- Name: trainer_plan_exercises trainer_plan_exercises_trainer_plan_day_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.trainer_plan_exercises
    ADD CONSTRAINT trainer_plan_exercises_trainer_plan_day_id_fkey FOREIGN KEY (trainer_plan_day_id) REFERENCES public.trainer_plan_days(id) ON DELETE CASCADE;


--
-- Name: trainer_plan_templates trainer_plan_templates_trainer_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.trainer_plan_templates
    ADD CONSTRAINT trainer_plan_templates_trainer_id_fkey FOREIGN KEY (trainer_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: training_day_exercises training_day_exercises_exercise_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_day_exercises
    ADD CONSTRAINT training_day_exercises_exercise_id_fkey FOREIGN KEY (exercise_id) REFERENCES public.exercise_catalog(id);


--
-- Name: training_day_exercises training_day_exercises_substitute_exercise_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_day_exercises
    ADD CONSTRAINT training_day_exercises_substitute_exercise_id_fkey FOREIGN KEY (substitute_exercise_id) REFERENCES public.exercise_catalog(id) ON DELETE SET NULL;


--
-- Name: training_day_exercises training_day_exercises_training_day_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_day_exercises
    ADD CONSTRAINT training_day_exercises_training_day_id_fkey FOREIGN KEY (training_day_id) REFERENCES public.training_days(id) ON DELETE CASCADE;


--
-- Name: training_days training_days_training_plan_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_days
    ADD CONSTRAINT training_days_training_plan_id_fkey FOREIGN KEY (training_plan_id) REFERENCES public.training_plans(id) ON DELETE CASCADE;


--
-- Name: training_plan_progress training_plan_progress_training_plan_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_plan_progress
    ADD CONSTRAINT training_plan_progress_training_plan_id_fkey FOREIGN KEY (training_plan_id) REFERENCES public.training_plans(id) ON DELETE CASCADE;


--
-- Name: training_plans training_plans_profile_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_plans
    ADD CONSTRAINT training_plans_profile_id_fkey FOREIGN KEY (profile_id) REFERENCES public.training_profiles(id) ON DELETE SET NULL;


--
-- Name: training_plans training_plans_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_plans
    ADD CONSTRAINT training_plans_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: training_profiles training_profiles_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_profiles
    ADD CONSTRAINT training_profiles_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: training_session_exercises training_session_exercises_training_day_exercise_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_session_exercises
    ADD CONSTRAINT training_session_exercises_training_day_exercise_id_fkey FOREIGN KEY (training_day_exercise_id) REFERENCES public.training_day_exercises(id) ON DELETE CASCADE;


--
-- Name: training_session_exercises training_session_exercises_training_session_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_session_exercises
    ADD CONSTRAINT training_session_exercises_training_session_id_fkey FOREIGN KEY (training_session_id) REFERENCES public.training_sessions(id) ON DELETE CASCADE;


--
-- Name: training_sessions training_sessions_training_day_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_sessions
    ADD CONSTRAINT training_sessions_training_day_id_fkey FOREIGN KEY (training_day_id) REFERENCES public.training_days(id) ON DELETE CASCADE;


--
-- Name: training_sessions training_sessions_training_plan_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_sessions
    ADD CONSTRAINT training_sessions_training_plan_id_fkey FOREIGN KEY (training_plan_id) REFERENCES public.training_plans(id) ON DELETE CASCADE;


--
-- Name: training_sessions training_sessions_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.training_sessions
    ADD CONSTRAINT training_sessions_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: user_profiles user_profiles_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.user_profiles
    ADD CONSTRAINT user_profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: fiscal_configuracoes Administradores consultam configuracao fiscal; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Administradores consultam configuracao fiscal" ON public.fiscal_configuracoes FOR SELECT TO authenticated USING (( SELECT public.is_viva_leve_admin() AS is_viva_leve_admin));


--
-- Name: documentos_fiscais Administradores consultam documentos fiscais; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Administradores consultam documentos fiscais" ON public.documentos_fiscais FOR SELECT TO authenticated USING (( SELECT public.is_viva_leve_admin() AS is_viva_leve_admin));


--
-- Name: fiscal_eventos Administradores consultam eventos fiscais; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Administradores consultam eventos fiscais" ON public.fiscal_eventos FOR SELECT TO authenticated USING (( SELECT public.is_viva_leve_admin() AS is_viva_leve_admin));


--
-- Name: fiscal_webhook_eventos Administradores consultam webhooks fiscais; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Administradores consultam webhooks fiscais" ON public.fiscal_webhook_eventos FOR SELECT TO authenticated USING (( SELECT public.is_viva_leve_admin() AS is_viva_leve_admin));


--
-- Name: empresa_auditoria Administradores leem auditoria da empresa; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Administradores leem auditoria da empresa" ON public.empresa_auditoria FOR SELECT TO authenticated USING (( SELECT public.is_viva_leve_admin() AS is_viva_leve_admin));


--
-- Name: exercise_substitutions Admins atualizam substituicoes de exercicios; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins atualizam substituicoes de exercicios" ON public.exercise_substitutions FOR UPDATE TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: pedidos Admins can insert pedidos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins can insert pedidos" ON public.pedidos FOR INSERT TO authenticated WITH CHECK (public.is_viva_leve_admin());


--
-- Name: produtos Admins can insert produtos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins can insert produtos" ON public.produtos FOR INSERT TO authenticated WITH CHECK (public.is_viva_leve_admin());


--
-- Name: admin_usuarios Admins can manage admin_usuarios; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins can manage admin_usuarios" ON public.admin_usuarios TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: admin_usuarios Admins can read admin_usuarios; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins can read admin_usuarios" ON public.admin_usuarios FOR SELECT TO authenticated USING (public.is_viva_leve_admin());


--
-- Name: pedidos Admins can read all pedidos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins can read all pedidos" ON public.pedidos FOR SELECT TO authenticated USING (public.is_viva_leve_admin());


--
-- Name: produtos Admins can read all produtos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins can read all produtos" ON public.produtos FOR SELECT TO authenticated USING (public.is_viva_leve_admin());


--
-- Name: pedidos Admins can update pedidos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins can update pedidos" ON public.pedidos FOR UPDATE TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: produtos Admins can update produtos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins can update produtos" ON public.produtos FOR UPDATE TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: meta_capi_entregas Admins consultam entregas CAPI; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins consultam entregas CAPI" ON public.meta_capi_entregas FOR SELECT TO authenticated USING (( SELECT public.is_viva_leve_admin() AS is_viva_leve_admin));


--
-- Name: loja_eventos Admins consultam eventos da loja; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins consultam eventos da loja" ON public.loja_eventos FOR SELECT TO authenticated USING (( SELECT public.is_viva_leve_admin() AS is_viva_leve_admin));


--
-- Name: exercise_substitutions Admins criam substituicoes de exercicios; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins criam substituicoes de exercicios" ON public.exercise_substitutions FOR INSERT TO authenticated WITH CHECK (public.is_viva_leve_admin());


--
-- Name: canais_loja Admins gerenciam canais; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins gerenciam canais" ON public.canais_loja TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: exercise_catalog Admins gerenciam catalogo de exercicios; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins gerenciam catalogo de exercicios" ON public.exercise_catalog TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: app_config Admins gerenciam configuracoes; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins gerenciam configuracoes" ON public.app_config TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: creditos_pagamento Admins gerenciam creditos de pagamento; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins gerenciam creditos de pagamento" ON public.creditos_pagamento TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: cupons_desconto Admins gerenciam cupons; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins gerenciam cupons" ON public.cupons_desconto TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: admin_usuario_roles Admins gerenciam funcoes especiais; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins gerenciam funcoes especiais" ON public.admin_usuario_roles TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: notification_schedules Admins gerenciam notificacoes; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins gerenciam notificacoes" ON public.notification_schedules TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: planos_gerados Admins gerenciam planos nutri; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins gerenciam planos nutri" ON public.planos_gerados TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: regioes_atendimento Admins gerenciam regioes atendimento; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins gerenciam regioes atendimento" ON public.regioes_atendimento TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: planos_requisicoes Admins gerenciam requisicoes nutri; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins gerenciam requisicoes nutri" ON public.planos_requisicoes TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: notification_deliveries Admins leem entregas de notificacoes; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins leem entregas de notificacoes" ON public.notification_deliveries FOR SELECT TO authenticated USING (public.is_viva_leve_admin());


--
-- Name: creditos_pagamento_movimentos Admins leem movimentos de creditos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins leem movimentos de creditos" ON public.creditos_pagamento_movimentos FOR SELECT TO authenticated USING (public.is_viva_leve_admin());


--
-- Name: compras_insumos Admins manage compras_insumos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins manage compras_insumos" ON public.compras_insumos TO authenticated USING (((auth.jwt() ->> 'email'::text) = ANY (ARRAY['[email-removido]'::text, '[email-removido]'::text, '[email-removido]'::text]))) WITH CHECK (((auth.jwt() ->> 'email'::text) = ANY (ARRAY['[email-removido]'::text, '[email-removido]'::text, '[email-removido]'::text])));


--
-- Name: insumos Admins manage insumos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins manage insumos" ON public.insumos TO authenticated USING (((auth.jwt() ->> 'email'::text) = ANY (ARRAY['[email-removido]'::text, '[email-removido]'::text, '[email-removido]'::text]))) WITH CHECK (((auth.jwt() ->> 'email'::text) = ANY (ARRAY['[email-removido]'::text, '[email-removido]'::text, '[email-removido]'::text])));


--
-- Name: itens_pedido Admins manage itens_pedido; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins manage itens_pedido" ON public.itens_pedido TO authenticated USING (((auth.jwt() ->> 'email'::text) = ANY (ARRAY['[email-removido]'::text, '[email-removido]'::text, '[email-removido]'::text]))) WITH CHECK (((auth.jwt() ->> 'email'::text) = ANY (ARRAY['[email-removido]'::text, '[email-removido]'::text, '[email-removido]'::text])));


--
-- Name: exercise_substitutions Admins removem substituicoes de exercicios; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Admins removem substituicoes de exercicios" ON public.exercise_substitutions FOR DELETE TO authenticated USING (public.is_viva_leve_admin());


--
-- Name: cupons_desconto Clientes criam proprios cupons; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Clientes criam proprios cupons" ON public.cupons_desconto FOR INSERT TO authenticated WITH CHECK (((auth.uid() = cliente_id) OR public.is_viva_leve_admin()));


--
-- Name: cupons_desconto Clientes leem proprios cupons; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Clientes leem proprios cupons" ON public.cupons_desconto FOR SELECT TO authenticated USING (((auth.uid() = cliente_id) OR public.is_viva_leve_admin()));


--
-- Name: pedidos Clients can insert own pedidos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Clients can insert own pedidos" ON public.pedidos FOR INSERT TO authenticated WITH CHECK ((auth.uid() = cliente_id));


--
-- Name: pedidos Clients can view own pedidos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Clients can view own pedidos" ON public.pedidos FOR SELECT TO authenticated USING ((auth.uid() = cliente_id));


--
-- Name: empresas Empresa principal ativa e publica; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Empresa principal ativa e publica" ON public.empresas FOR SELECT TO authenticated, anon USING (((ativo = true) AND (principal = true)));


--
-- Name: trainer_plan_templates Gestores atualizam templates; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Gestores atualizam templates" ON public.trainer_plan_templates FOR UPDATE TO authenticated USING (((trainer_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin())) WITH CHECK (((trainer_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin()));


--
-- Name: trainer_plan_templates Gestores criam templates; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Gestores criam templates" ON public.trainer_plan_templates FOR INSERT TO authenticated WITH CHECK (((trainer_id = ( SELECT auth.uid() AS uid)) AND public.can_manage_training()));


--
-- Name: trainer_plan_days Gestores gerenciam dias de templates; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Gestores gerenciam dias de templates" ON public.trainer_plan_days TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.trainer_plan_templates t
  WHERE ((t.id = trainer_plan_days.template_id) AND ((t.trainer_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin()))))) WITH CHECK ((EXISTS ( SELECT 1
   FROM public.trainer_plan_templates t
  WHERE ((t.id = trainer_plan_days.template_id) AND ((t.trainer_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin())))));


--
-- Name: trainer_plan_exercises Gestores gerenciam exercicios de templates; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Gestores gerenciam exercicios de templates" ON public.trainer_plan_exercises TO authenticated USING ((EXISTS ( SELECT 1
   FROM (public.trainer_plan_days d
     JOIN public.trainer_plan_templates t ON ((t.id = d.template_id)))
  WHERE ((d.id = trainer_plan_exercises.trainer_plan_day_id) AND ((t.trainer_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin()))))) WITH CHECK ((EXISTS ( SELECT 1
   FROM (public.trainer_plan_days d
     JOIN public.trainer_plan_templates t ON ((t.id = d.template_id)))
  WHERE ((d.id = trainer_plan_exercises.trainer_plan_day_id) AND ((t.trainer_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin())))));


--
-- Name: trainer_plan_templates Gestores leem templates permitidos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Gestores leem templates permitidos" ON public.trainer_plan_templates FOR SELECT TO authenticated USING (((trainer_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin() OR (EXISTS ( SELECT 1
   FROM public.trainer_plan_assignments a
  WHERE ((a.template_id = a.id) AND (a.student_id = ( SELECT auth.uid() AS uid)))))));


--
-- Name: trainer_plan_templates Gestores removem templates; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Gestores removem templates" ON public.trainer_plan_templates FOR DELETE TO authenticated USING (((trainer_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin()));


--
-- Name: receitas_externas Leitura publica de receitas; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Leitura publica de receitas" ON public.receitas_externas FOR SELECT USING (true);


--
-- Name: produtos Public can read active produtos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Public can read active produtos" ON public.produtos FOR SELECT TO authenticated, anon USING (((ativo = true) OR public.is_viva_leve_admin()));


--
-- Name: tabela_taco Public can read tabela_taco; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Public can read tabela_taco" ON public.tabela_taco FOR SELECT TO authenticated, anon USING (true);


--
-- Name: canais_loja Publico le canais ativos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Publico le canais ativos" ON public.canais_loja FOR SELECT TO authenticated, anon USING (((ativo = true) OR public.is_viva_leve_admin()));


--
-- Name: app_config Publico le configuracoes; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Publico le configuracoes" ON public.app_config FOR SELECT TO authenticated, anon USING (true);


--
-- Name: regioes_atendimento Publico le regioes ativas; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Publico le regioes ativas" ON public.regioes_atendimento FOR SELECT TO authenticated, anon USING (((status = 'ativa'::text) OR public.is_viva_leve_admin()));


--
-- Name: loja_acessos Telemetria sem acesso direto; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Telemetria sem acesso direto" ON public.loja_acessos AS RESTRICTIVE TO authenticated, anon USING (false) WITH CHECK (false);


--
-- Name: trainer_plan_assignments Treinadores atualizam proprias atribuicoes; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Treinadores atualizam proprias atribuicoes" ON public.trainer_plan_assignments FOR UPDATE TO authenticated USING (((trainer_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin())) WITH CHECK (((trainer_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin()));


--
-- Name: trainer_plan_assignments Treinadores criam atribuicoes; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Treinadores criam atribuicoes" ON public.trainer_plan_assignments FOR INSERT TO authenticated WITH CHECK (((trainer_id = ( SELECT auth.uid() AS uid)) AND public.can_manage_training()));


--
-- Name: training_days Treinadores leem dias vinculados; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Treinadores leem dias vinculados" ON public.training_days FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.trainer_plan_assignments a
  WHERE ((a.activated_plan_id = training_days.training_plan_id) AND (a.trainer_id = ( SELECT auth.uid() AS uid))))));


--
-- Name: training_session_exercises Treinadores leem execucoes vinculadas; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Treinadores leem execucoes vinculadas" ON public.training_session_exercises FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM (public.training_sessions s
     JOIN public.trainer_plan_assignments a ON ((a.activated_plan_id = s.training_plan_id)))
  WHERE ((s.id = training_session_exercises.training_session_id) AND (a.trainer_id = ( SELECT auth.uid() AS uid))))));


--
-- Name: training_day_exercises Treinadores leem exercicios vinculados; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Treinadores leem exercicios vinculados" ON public.training_day_exercises FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM (public.training_days d
     JOIN public.trainer_plan_assignments a ON ((a.activated_plan_id = d.training_plan_id)))
  WHERE ((d.id = training_day_exercises.training_day_id) AND (a.trainer_id = ( SELECT auth.uid() AS uid))))));


--
-- Name: perfis Treinadores leem perfis de alunos vinculados; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Treinadores leem perfis de alunos vinculados" ON public.perfis FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.trainer_plan_assignments a
  WHERE ((a.student_id = a.id) AND (a.trainer_id = ( SELECT auth.uid() AS uid))))));


--
-- Name: training_plans Treinadores leem planos vinculados; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Treinadores leem planos vinculados" ON public.training_plans FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.trainer_plan_assignments a
  WHERE ((a.activated_plan_id = a.id) AND (a.trainer_id = ( SELECT auth.uid() AS uid))))));


--
-- Name: trainer_plan_assignments Treinadores leem proprias atribuicoes; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Treinadores leem proprias atribuicoes" ON public.trainer_plan_assignments FOR SELECT TO authenticated USING (((trainer_id = ( SELECT auth.uid() AS uid)) OR (student_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin()));


--
-- Name: training_sessions Treinadores leem sessoes vinculadas; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Treinadores leem sessoes vinculadas" ON public.training_sessions FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.trainer_plan_assignments a
  WHERE ((a.activated_plan_id = training_sessions.training_plan_id) AND (a.trainer_id = ( SELECT auth.uid() AS uid))))));


--
-- Name: historico_refeicoes Users can delete own diet; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Users can delete own diet" ON public.historico_refeicoes FOR DELETE TO authenticated USING ((auth.uid() = cliente_id));


--
-- Name: historico_refeicoes Users can insert own diet; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Users can insert own diet" ON public.historico_refeicoes FOR INSERT TO authenticated WITH CHECK ((auth.uid() = cliente_id));


--
-- Name: user_profiles Users can insert own profile; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Users can insert own profile" ON public.user_profiles FOR INSERT TO authenticated WITH CHECK ((auth.uid() = id));


--
-- Name: historico_refeicoes Users can read own diet; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Users can read own diet" ON public.historico_refeicoes FOR SELECT TO authenticated USING ((auth.uid() = cliente_id));


--
-- Name: user_profiles Users can read own profile; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Users can read own profile" ON public.user_profiles FOR SELECT TO authenticated USING ((auth.uid() = id));


--
-- Name: historico_refeicoes Users can update own diet; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Users can update own diet" ON public.historico_refeicoes FOR UPDATE TO authenticated USING ((auth.uid() = cliente_id)) WITH CHECK ((auth.uid() = cliente_id));


--
-- Name: user_profiles Users can update own profile; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Users can update own profile" ON public.user_profiles FOR UPDATE TO authenticated USING ((auth.uid() = id)) WITH CHECK ((auth.uid() = id));


--
-- Name: planos_gerados Usuarios atualizam proprios planos nutri; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios atualizam proprios planos nutri" ON public.planos_gerados FOR UPDATE TO authenticated USING ((( SELECT auth.uid() AS uid) = user_id)) WITH CHECK ((( SELECT auth.uid() AS uid) = user_id));


--
-- Name: training_plans Usuarios atualizam proprios planos treino; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios atualizam proprios planos treino" ON public.training_plans FOR UPDATE TO authenticated USING (((( SELECT auth.uid() AS uid) = user_id) OR public.is_viva_leve_admin())) WITH CHECK (((( SELECT auth.uid() AS uid) = user_id) OR public.is_viva_leve_admin()));


--
-- Name: planos_requisicoes Usuarios concluem proprias requisicoes nutri automaticas; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios concluem proprias requisicoes nutri automaticas" ON public.planos_requisicoes FOR UPDATE TO authenticated USING ((( SELECT auth.uid() AS uid) = user_id)) WITH CHECK (((( SELECT auth.uid() AS uid) = user_id) AND (status = 'concluido'::text)));


--
-- Name: training_days Usuarios criam dias dos proprios planos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios criam dias dos proprios planos" ON public.training_days FOR INSERT TO authenticated WITH CHECK ((EXISTS ( SELECT 1
   FROM public.training_plans p
  WHERE ((p.id = training_days.training_plan_id) AND (p.user_id = ( SELECT auth.uid() AS uid))))));


--
-- Name: training_day_exercises Usuarios criam exercicios dos proprios treinos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios criam exercicios dos proprios treinos" ON public.training_day_exercises FOR INSERT TO authenticated WITH CHECK ((EXISTS ( SELECT 1
   FROM (public.training_days d
     JOIN public.training_plans p ON ((p.id = d.training_plan_id)))
  WHERE ((d.id = training_day_exercises.training_day_id) AND (p.user_id = ( SELECT auth.uid() AS uid))))));


--
-- Name: training_plan_progress Usuarios criam progresso dos proprios planos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios criam progresso dos proprios planos" ON public.training_plan_progress FOR INSERT TO authenticated WITH CHECK ((EXISTS ( SELECT 1
   FROM public.training_plans p
  WHERE ((p.id = training_plan_progress.training_plan_id) AND (p.user_id = ( SELECT auth.uid() AS uid))))));


--
-- Name: planos_requisicoes Usuarios criam propria requisicao nutri; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios criam propria requisicao nutri" ON public.planos_requisicoes FOR INSERT TO authenticated WITH CHECK ((( SELECT auth.uid() AS uid) = user_id));


--
-- Name: training_plans Usuarios criam proprios planos treino; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios criam proprios planos treino" ON public.training_plans FOR INSERT TO authenticated WITH CHECK ((( SELECT auth.uid() AS uid) = user_id));


--
-- Name: training_session_exercises Usuarios gerenciam exercicios das proprias sessoes; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios gerenciam exercicios das proprias sessoes" ON public.training_session_exercises TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.training_sessions s
  WHERE ((s.id = training_session_exercises.training_session_id) AND ((s.user_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin()))))) WITH CHECK ((EXISTS ( SELECT 1
   FROM public.training_sessions s
  WHERE ((s.id = training_session_exercises.training_session_id) AND ((s.user_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin())))));


--
-- Name: push_subscriptions Usuarios gerenciam proprias inscricoes push; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios gerenciam proprias inscricoes push" ON public.push_subscriptions TO authenticated USING ((( SELECT auth.uid() AS uid) = user_id)) WITH CHECK ((( SELECT auth.uid() AS uid) = user_id));


--
-- Name: training_sessions Usuarios gerenciam proprias sessoes treino; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios gerenciam proprias sessoes treino" ON public.training_sessions TO authenticated USING (((( SELECT auth.uid() AS uid) = user_id) OR public.is_viva_leve_admin())) WITH CHECK (((( SELECT auth.uid() AS uid) = user_id) OR public.is_viva_leve_admin()));


--
-- Name: training_profiles Usuarios gerenciam proprio perfil treino; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios gerenciam proprio perfil treino" ON public.training_profiles TO authenticated USING ((( SELECT auth.uid() AS uid) = user_id)) WITH CHECK ((( SELECT auth.uid() AS uid) = user_id));


--
-- Name: planos_gerados Usuarios inserem proprios planos nutri automaticos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios inserem proprios planos nutri automaticos" ON public.planos_gerados FOR INSERT TO authenticated WITH CHECK (((( SELECT auth.uid() AS uid) = user_id) AND (EXISTS ( SELECT 1
   FROM public.planos_requisicoes r
  WHERE ((r.id = planos_gerados.requisicao_id) AND (r.user_id = ( SELECT auth.uid() AS uid)))))));


--
-- Name: exercise_catalog Usuarios leem catalogo de exercicios; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios leem catalogo de exercicios" ON public.exercise_catalog FOR SELECT TO authenticated USING (((is_active = true) OR public.is_viva_leve_admin()));


--
-- Name: trainer_plan_days Usuarios leem dias de templates permitidos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios leem dias de templates permitidos" ON public.trainer_plan_days FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.trainer_plan_templates t
  WHERE ((t.id = trainer_plan_days.template_id) AND ((t.trainer_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin() OR (EXISTS ( SELECT 1
           FROM public.trainer_plan_assignments a
          WHERE ((a.template_id = t.id) AND (a.student_id = ( SELECT auth.uid() AS uid))))))))));


--
-- Name: training_days Usuarios leem dias dos proprios planos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios leem dias dos proprios planos" ON public.training_days FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.training_plans p
  WHERE ((p.id = training_days.training_plan_id) AND ((p.user_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin())))));


--
-- Name: trainer_plan_exercises Usuarios leem exercicios de templates permitidos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios leem exercicios de templates permitidos" ON public.trainer_plan_exercises FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM (public.trainer_plan_days d
     JOIN public.trainer_plan_templates t ON ((t.id = d.template_id)))
  WHERE ((d.id = trainer_plan_exercises.trainer_plan_day_id) AND ((t.trainer_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin() OR (EXISTS ( SELECT 1
           FROM public.trainer_plan_assignments a
          WHERE ((a.template_id = t.id) AND (a.student_id = ( SELECT auth.uid() AS uid))))))))));


--
-- Name: training_day_exercises Usuarios leem exercicios dos proprios treinos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios leem exercicios dos proprios treinos" ON public.training_day_exercises FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM (public.training_days d
     JOIN public.training_plans p ON ((p.id = d.training_plan_id)))
  WHERE ((d.id = training_day_exercises.training_day_id) AND ((p.user_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin())))));


--
-- Name: training_plan_progress Usuarios leem progresso dos proprios planos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios leem progresso dos proprios planos" ON public.training_plan_progress FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.training_plans p
  WHERE ((p.id = training_plan_progress.training_plan_id) AND ((p.user_id = ( SELECT auth.uid() AS uid)) OR public.is_viva_leve_admin())))));


--
-- Name: admin_usuario_roles Usuarios leem proprias funcoes especiais; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios leem proprias funcoes especiais" ON public.admin_usuario_roles FOR SELECT TO authenticated USING ((lower(email) = lower(COALESCE((( SELECT auth.jwt() AS jwt) ->> 'email'::text), ''::text))));


--
-- Name: notification_inbox Usuarios leem proprias notificacoes; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios leem proprias notificacoes" ON public.notification_inbox FOR SELECT TO authenticated USING ((( SELECT auth.uid() AS uid) = user_id));


--
-- Name: planos_requisicoes Usuarios leem proprias requisicoes nutri; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios leem proprias requisicoes nutri" ON public.planos_requisicoes FOR SELECT TO authenticated USING ((( SELECT auth.uid() AS uid) = user_id));


--
-- Name: perfis_clientes Usuarios leem proprio endereco ou admin; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios leem proprio endereco ou admin" ON public.perfis_clientes FOR SELECT TO authenticated USING (((( SELECT auth.uid() AS uid) = id) OR public.is_viva_leve_admin()));


--
-- Name: perfis Usuarios leem proprio perfil ou admin; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios leem proprio perfil ou admin" ON public.perfis FOR SELECT TO authenticated USING (((( SELECT auth.uid() AS uid) = id) OR public.is_viva_leve_admin()));


--
-- Name: planos_gerados Usuarios leem proprios planos nutri; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios leem proprios planos nutri" ON public.planos_gerados FOR SELECT TO authenticated USING ((( SELECT auth.uid() AS uid) = user_id));


--
-- Name: training_plans Usuarios leem proprios planos treino; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios leem proprios planos treino" ON public.training_plans FOR SELECT TO authenticated USING (((( SELECT auth.uid() AS uid) = user_id) OR public.is_viva_leve_admin()));


--
-- Name: native_push_tokens Usuarios leem proprios tokens nativos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios leem proprios tokens nativos" ON public.native_push_tokens FOR SELECT TO authenticated USING ((( SELECT auth.uid() AS uid) = user_id));


--
-- Name: exercise_substitutions Usuarios leem substituicoes de exercicios; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios leem substituicoes de exercicios" ON public.exercise_substitutions FOR SELECT TO authenticated USING (((is_active = true) OR public.is_viva_leve_admin()));


--
-- Name: notification_inbox Usuarios marcam proprias notificacoes; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios marcam proprias notificacoes" ON public.notification_inbox FOR UPDATE TO authenticated USING ((( SELECT auth.uid() AS uid) = user_id)) WITH CHECK ((( SELECT auth.uid() AS uid) = user_id));


--
-- Name: native_push_tokens Usuarios removem proprios tokens nativos; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuarios removem proprios tokens nativos" ON public.native_push_tokens FOR DELETE TO authenticated USING ((( SELECT auth.uid() AS uid) = user_id));


--
-- Name: diario_dieta Usuário apaga próprio diário; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuário apaga próprio diário" ON public.diario_dieta FOR DELETE TO authenticated USING ((auth.uid() = cliente_id));


--
-- Name: diario_dieta Usuário atualiza próprio diário; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuário atualiza próprio diário" ON public.diario_dieta FOR UPDATE TO authenticated USING ((auth.uid() = cliente_id)) WITH CHECK ((auth.uid() = cliente_id));


--
-- Name: perfis_clientes Usuário atualiza próprio endereço; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuário atualiza próprio endereço" ON public.perfis_clientes FOR UPDATE TO authenticated USING ((auth.uid() = id)) WITH CHECK ((auth.uid() = id));


--
-- Name: perfis Usuário atualiza próprio perfil; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuário atualiza próprio perfil" ON public.perfis FOR UPDATE TO authenticated USING ((auth.uid() = id)) WITH CHECK ((auth.uid() = id));


--
-- Name: diario_dieta Usuário cria entrada no diário; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuário cria entrada no diário" ON public.diario_dieta FOR INSERT TO authenticated WITH CHECK ((auth.uid() = cliente_id));


--
-- Name: perfis_clientes Usuário cria próprio endereço; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuário cria próprio endereço" ON public.perfis_clientes FOR INSERT TO authenticated WITH CHECK ((auth.uid() = id));


--
-- Name: perfis Usuário cria próprio perfil; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuário cria próprio perfil" ON public.perfis FOR INSERT TO authenticated WITH CHECK ((auth.uid() = id));


--
-- Name: diario_dieta Usuário lê próprio diário; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Usuário lê próprio diário" ON public.diario_dieta FOR SELECT TO authenticated USING ((auth.uid() = cliente_id));


--
-- Name: admin_usuario_roles; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.admin_usuario_roles ENABLE ROW LEVEL SECURITY;

--
-- Name: admin_usuarios; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.admin_usuarios ENABLE ROW LEVEL SECURITY;

--
-- Name: app_config; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.app_config ENABLE ROW LEVEL SECURITY;

--
-- Name: canais_loja; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.canais_loja ENABLE ROW LEVEL SECURITY;

--
-- Name: compras_insumos; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.compras_insumos ENABLE ROW LEVEL SECURITY;

--
-- Name: creditos_pagamento; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.creditos_pagamento ENABLE ROW LEVEL SECURITY;

--
-- Name: creditos_pagamento_movimentos; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.creditos_pagamento_movimentos ENABLE ROW LEVEL SECURITY;

--
-- Name: cupons_desconto; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.cupons_desconto ENABLE ROW LEVEL SECURITY;

--
-- Name: diario_dieta; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.diario_dieta ENABLE ROW LEVEL SECURITY;

--
-- Name: documentos_fiscais; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.documentos_fiscais ENABLE ROW LEVEL SECURITY;

--
-- Name: empresa_auditoria; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.empresa_auditoria ENABLE ROW LEVEL SECURITY;

--
-- Name: empresas; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.empresas ENABLE ROW LEVEL SECURITY;

--
-- Name: entregas_historico; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.entregas_historico ENABLE ROW LEVEL SECURITY;

--
-- Name: entregas_historico entregas_historico_leitura_autorizada; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY entregas_historico_leitura_autorizada ON public.entregas_historico FOR SELECT TO authenticated USING (public.pode_ver_historico_entrega(pedido_id));


--
-- Name: estoque_reservas_kit; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.estoque_reservas_kit ENABLE ROW LEVEL SECURITY;

--
-- Name: estoque_reservas_kit estoque_reservas_kit_bloquear_acesso_direto; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY estoque_reservas_kit_bloquear_acesso_direto ON public.estoque_reservas_kit AS RESTRICTIVE USING (false) WITH CHECK (false);


--
-- Name: exercise_catalog; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.exercise_catalog ENABLE ROW LEVEL SECURITY;

--
-- Name: exercise_substitutions; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.exercise_substitutions ENABLE ROW LEVEL SECURITY;

--
-- Name: financeiro_categorias financeiro_admin_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financeiro_admin_insert ON public.financeiro_categorias FOR INSERT TO authenticated WITH CHECK (public.is_viva_leve_admin());


--
-- Name: financeiro_centros_custo financeiro_admin_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financeiro_admin_insert ON public.financeiro_centros_custo FOR INSERT TO authenticated WITH CHECK (public.is_viva_leve_admin());


--
-- Name: financeiro_fornecedores financeiro_admin_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financeiro_admin_insert ON public.financeiro_fornecedores FOR INSERT TO authenticated WITH CHECK (public.is_viva_leve_admin());


--
-- Name: financeiro_lancamentos financeiro_admin_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financeiro_admin_insert ON public.financeiro_lancamentos FOR INSERT TO authenticated WITH CHECK (public.is_viva_leve_admin());


--
-- Name: financeiro_parcelas financeiro_admin_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financeiro_admin_insert ON public.financeiro_parcelas FOR INSERT TO authenticated WITH CHECK (public.is_viva_leve_admin());


--
-- Name: financeiro_categorias financeiro_admin_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financeiro_admin_select ON public.financeiro_categorias FOR SELECT TO authenticated USING (public.is_viva_leve_admin());


--
-- Name: financeiro_centros_custo financeiro_admin_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financeiro_admin_select ON public.financeiro_centros_custo FOR SELECT TO authenticated USING (public.is_viva_leve_admin());


--
-- Name: financeiro_fornecedores financeiro_admin_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financeiro_admin_select ON public.financeiro_fornecedores FOR SELECT TO authenticated USING (public.is_viva_leve_admin());


--
-- Name: financeiro_lancamentos financeiro_admin_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financeiro_admin_select ON public.financeiro_lancamentos FOR SELECT TO authenticated USING (public.is_viva_leve_admin());


--
-- Name: financeiro_parcelas financeiro_admin_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financeiro_admin_select ON public.financeiro_parcelas FOR SELECT TO authenticated USING (public.is_viva_leve_admin());


--
-- Name: financeiro_categorias financeiro_admin_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financeiro_admin_update ON public.financeiro_categorias FOR UPDATE TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: financeiro_centros_custo financeiro_admin_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financeiro_admin_update ON public.financeiro_centros_custo FOR UPDATE TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: financeiro_fornecedores financeiro_admin_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financeiro_admin_update ON public.financeiro_fornecedores FOR UPDATE TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: financeiro_lancamentos financeiro_admin_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financeiro_admin_update ON public.financeiro_lancamentos FOR UPDATE TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: financeiro_parcelas financeiro_admin_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financeiro_admin_update ON public.financeiro_parcelas FOR UPDATE TO authenticated USING (public.is_viva_leve_admin()) WITH CHECK (public.is_viva_leve_admin());


--
-- Name: financeiro_categorias; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.financeiro_categorias ENABLE ROW LEVEL SECURITY;

--
-- Name: financeiro_centros_custo; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.financeiro_centros_custo ENABLE ROW LEVEL SECURITY;

--
-- Name: financeiro_fornecedores; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.financeiro_fornecedores ENABLE ROW LEVEL SECURITY;

--
-- Name: financeiro_lancamentos; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.financeiro_lancamentos ENABLE ROW LEVEL SECURITY;

--
-- Name: financeiro_parcelas; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.financeiro_parcelas ENABLE ROW LEVEL SECURITY;

--
-- Name: fiscal_configuracoes; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.fiscal_configuracoes ENABLE ROW LEVEL SECURITY;

--
-- Name: fiscal_eventos; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.fiscal_eventos ENABLE ROW LEVEL SECURITY;

--
-- Name: fiscal_webhook_eventos; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.fiscal_webhook_eventos ENABLE ROW LEVEL SECURITY;

--
-- Name: historico_refeicoes; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.historico_refeicoes ENABLE ROW LEVEL SECURITY;

--
-- Name: insumos; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.insumos ENABLE ROW LEVEL SECURITY;

--
-- Name: itens_pedido; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.itens_pedido ENABLE ROW LEVEL SECURITY;

--
-- Name: loja_acessos; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.loja_acessos ENABLE ROW LEVEL SECURITY;

--
-- Name: loja_eventos; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.loja_eventos ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_ai_budget_alerts; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_ai_budget_alerts ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_ai_budget_alerts marketing_ai_budget_alerts_admin_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_ai_budget_alerts_admin_select ON public.marketing_ai_budget_alerts FOR SELECT TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text]));


--
-- Name: marketing_ai_budget_settings; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_ai_budget_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_ai_budget_settings marketing_ai_budget_settings_admin_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_ai_budget_settings_admin_select ON public.marketing_ai_budget_settings FOR SELECT TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text]));


--
-- Name: marketing_ai_usage; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_ai_usage ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_ai_usage marketing_ai_usage_admin_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_ai_usage_admin_select ON public.marketing_ai_usage FOR SELECT TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text]));


--
-- Name: marketing_ai_usage_allocations; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_ai_usage_allocations ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_ai_usage_allocations marketing_ai_usage_allocations_admin_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_ai_usage_allocations_admin_select ON public.marketing_ai_usage_allocations FOR SELECT TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text]));


--
-- Name: marketing_assets; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_assets ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_assets marketing_assets_admin_delete; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_assets_admin_delete ON public.marketing_assets FOR DELETE TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active AND (r.role = 'admin'::text)))));


--
-- Name: marketing_assets marketing_assets_staff_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_assets_staff_insert ON public.marketing_assets FOR INSERT TO authenticated WITH CHECK ((private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text]) AND (EXISTS ( SELECT 1
   FROM public.marketing_contents c
  WHERE ((c.id = marketing_assets.content_id) AND (c.status = 'DRAFT'::public.marketing_content_status))))));


--
-- Name: marketing_assets marketing_assets_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_assets_staff_select ON public.marketing_assets FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active))));


--
-- Name: marketing_assets marketing_assets_staff_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_assets_staff_update ON public.marketing_assets FOR UPDATE TO authenticated USING ((private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text]) AND (EXISTS ( SELECT 1
   FROM public.marketing_contents c
  WHERE ((c.id = marketing_assets.content_id) AND (c.status = 'DRAFT'::public.marketing_content_status)))))) WITH CHECK ((private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text]) AND (EXISTS ( SELECT 1
   FROM public.marketing_contents c
  WHERE ((c.id = marketing_assets.content_id) AND (c.status = 'DRAFT'::public.marketing_content_status))))));


--
-- Name: marketing_audit_logs; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_audit_logs ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_audit_logs marketing_audit_logs_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_audit_logs_staff_select ON public.marketing_audit_logs FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active))));


--
-- Name: marketing_audit_logs marketing_audit_staff_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_audit_staff_insert ON public.marketing_audit_logs FOR INSERT TO authenticated WITH CHECK ((actor_email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)));


--
-- Name: marketing_brand_assets; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_brand_assets ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_brand_assets marketing_brand_assets_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_brand_assets_staff_select ON public.marketing_brand_assets FOR SELECT TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text, 'approver'::text, 'viewer'::text]));


--
-- Name: marketing_brand_profiles; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_brand_profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_brand_profiles marketing_brand_profiles_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_brand_profiles_staff_select ON public.marketing_brand_profiles FOR SELECT TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text, 'approver'::text, 'viewer'::text]));


--
-- Name: marketing_campaigns; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_campaigns ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_campaigns marketing_campaigns_admin_delete; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_campaigns_admin_delete ON public.marketing_campaigns FOR DELETE TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active AND (r.role = 'admin'::text)))));


--
-- Name: marketing_campaigns marketing_campaigns_staff_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_campaigns_staff_insert ON public.marketing_campaigns FOR INSERT TO authenticated WITH CHECK ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active AND (r.role = ANY (ARRAY['admin'::text, 'editor'::text]))))));


--
-- Name: marketing_campaigns marketing_campaigns_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_campaigns_staff_select ON public.marketing_campaigns FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active))));


--
-- Name: marketing_campaigns marketing_campaigns_staff_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_campaigns_staff_update ON public.marketing_campaigns FOR UPDATE TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active AND (r.role = ANY (ARRAY['admin'::text, 'editor'::text])))))) WITH CHECK ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active AND (r.role = ANY (ARRAY['admin'::text, 'editor'::text]))))));


--
-- Name: marketing_comments; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_comments ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_comments marketing_comments_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_comments_staff_select ON public.marketing_comments FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active))));


--
-- Name: marketing_content_cards; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_content_cards ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_content_cards marketing_content_cards_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_content_cards_staff_select ON public.marketing_content_cards FOR SELECT TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text, 'approver'::text, 'viewer'::text]));


--
-- Name: marketing_content_radar; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_content_radar ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_content_radar marketing_content_radar_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_content_radar_staff_select ON public.marketing_content_radar FOR SELECT TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text, 'approver'::text, 'viewer'::text]));


--
-- Name: marketing_content_versions; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_content_versions ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_content_versions marketing_content_versions_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_content_versions_staff_select ON public.marketing_content_versions FOR SELECT TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text, 'approver'::text, 'viewer'::text]));


--
-- Name: marketing_contents; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_contents ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_contents marketing_contents_admin_delete; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_contents_admin_delete ON public.marketing_contents FOR DELETE TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active AND (r.role = 'admin'::text)))));


--
-- Name: marketing_contents marketing_contents_editor_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_contents_editor_insert ON public.marketing_contents FOR INSERT TO authenticated WITH CHECK (((created_by = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND (updated_by = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND (EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active AND (r.role = ANY (ARRAY['admin'::text, 'editor'::text])))))));


--
-- Name: marketing_contents marketing_contents_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_contents_staff_select ON public.marketing_contents FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active))));


--
-- Name: marketing_contents marketing_contents_staff_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_contents_staff_update ON public.marketing_contents FOR UPDATE TO authenticated USING (((status = ANY (ARRAY['DRAFT'::public.marketing_content_status, 'PENDING_APPROVAL'::public.marketing_content_status])) AND private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text, 'approver'::text]))) WITH CHECK (((status = ANY (ARRAY['DRAFT'::public.marketing_content_status, 'PENDING_APPROVAL'::public.marketing_content_status])) AND (updated_by = ( SELECT (auth.jwt() ->> 'email'::text))) AND private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text, 'approver'::text])));


--
-- Name: marketing_edit_history; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_edit_history ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_edit_history marketing_edit_history_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_edit_history_staff_select ON public.marketing_edit_history FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active))));


--
-- Name: marketing_engagement_suggestions marketing_engagement_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_engagement_staff_select ON public.marketing_engagement_suggestions FOR SELECT TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text, 'approver'::text, 'analyst'::text]));


--
-- Name: marketing_engagement_suggestions marketing_engagement_staff_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_engagement_staff_update ON public.marketing_engagement_suggestions FOR UPDATE TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text, 'approver'::text])) WITH CHECK ((private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text, 'approver'::text]) AND (updated_by = (( SELECT auth.jwt() AS jwt) ->> 'email'::text))));


--
-- Name: marketing_engagement_suggestions; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_engagement_suggestions ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_generation_batches; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_generation_batches ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_generation_batches marketing_generation_batches_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_generation_batches_staff_select ON public.marketing_generation_batches FOR SELECT TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text, 'approver'::text, 'viewer'::text]));


--
-- Name: marketing_generation_jobs; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_generation_jobs ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_generation_jobs marketing_generation_jobs_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_generation_jobs_staff_select ON public.marketing_generation_jobs FOR SELECT TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text, 'approver'::text, 'viewer'::text]));


--
-- Name: marketing_edit_history marketing_history_staff_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_history_staff_insert ON public.marketing_edit_history FOR INSERT TO authenticated WITH CHECK ((actor_email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)));


--
-- Name: marketing_instagram_accounts; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_instagram_accounts ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_instagram_accounts marketing_instagram_accounts_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_instagram_accounts_staff_select ON public.marketing_instagram_accounts FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active))));


--
-- Name: marketing_instagram_credentials; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_instagram_credentials ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_instagram_credentials marketing_instagram_credentials_deny_client; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_instagram_credentials_deny_client ON public.marketing_instagram_credentials AS RESTRICTIVE TO authenticated USING (false) WITH CHECK (false);


--
-- Name: marketing_instagram_posts; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_instagram_posts ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_instagram_posts marketing_instagram_posts_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_instagram_posts_staff_select ON public.marketing_instagram_posts FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active))));


--
-- Name: marketing_metrics; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_metrics ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_metrics marketing_metrics_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_metrics_staff_select ON public.marketing_metrics FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active))));


--
-- Name: marketing_oauth_states; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_oauth_states ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_oauth_states marketing_oauth_states_deny_client; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_oauth_states_deny_client ON public.marketing_oauth_states AS RESTRICTIVE TO authenticated USING (false) WITH CHECK (false);


--
-- Name: marketing_product_assets; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_product_assets ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_product_assets marketing_product_assets_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_product_assets_staff_select ON public.marketing_product_assets FOR SELECT TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text, 'approver'::text, 'viewer'::text]));


--
-- Name: marketing_publish_attempts; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_publish_attempts ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_publish_attempts marketing_publish_attempts_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_publish_attempts_staff_select ON public.marketing_publish_attempts FOR SELECT TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text, 'approver'::text, 'analyst'::text]));


--
-- Name: marketing_radar_runs; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_radar_runs ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_radar_runs marketing_radar_runs_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_radar_runs_staff_select ON public.marketing_radar_runs FOR SELECT TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text, 'editor'::text, 'approver'::text, 'viewer'::text]));


--
-- Name: marketing_user_roles marketing_roles_admin_delete; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_roles_admin_delete ON public.marketing_user_roles FOR DELETE TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text]));


--
-- Name: marketing_user_roles marketing_roles_admin_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_roles_admin_insert ON public.marketing_user_roles FOR INSERT TO authenticated WITH CHECK (private.marketing_has_any_role(ARRAY['admin'::text]));


--
-- Name: marketing_user_roles marketing_roles_admin_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_roles_admin_update ON public.marketing_user_roles FOR UPDATE TO authenticated USING (private.marketing_has_any_role(ARRAY['admin'::text])) WITH CHECK (private.marketing_has_any_role(ARRAY['admin'::text]));


--
-- Name: marketing_user_roles marketing_roles_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_roles_read ON public.marketing_user_roles FOR SELECT TO authenticated USING ((((lower(email) = lower((( SELECT auth.jwt() AS jwt) ->> 'email'::text))) AND active) OR private.marketing_has_any_role(ARRAY['admin'::text])));


--
-- Name: marketing_suggested_replies; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_suggested_replies ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_suggested_replies marketing_suggested_replies_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_suggested_replies_staff_select ON public.marketing_suggested_replies FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active))));


--
-- Name: marketing_sync_runs; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_sync_runs ENABLE ROW LEVEL SECURITY;

--
-- Name: marketing_sync_runs marketing_sync_runs_staff_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY marketing_sync_runs_staff_select ON public.marketing_sync_runs FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.marketing_user_roles r
  WHERE ((r.email = (( SELECT auth.jwt() AS jwt) ->> 'email'::text)) AND r.active))));


--
-- Name: marketing_user_roles; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.marketing_user_roles ENABLE ROW LEVEL SECURITY;

--
-- Name: meta_capi_entregas; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.meta_capi_entregas ENABLE ROW LEVEL SECURITY;

--
-- Name: native_push_tokens; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.native_push_tokens ENABLE ROW LEVEL SECURITY;

--
-- Name: notification_deliveries; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.notification_deliveries ENABLE ROW LEVEL SECURITY;

--
-- Name: notification_inbox; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.notification_inbox ENABLE ROW LEVEL SECURITY;

--
-- Name: notification_schedules; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.notification_schedules ENABLE ROW LEVEL SECURITY;

--
-- Name: pedidos; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.pedidos ENABLE ROW LEVEL SECURITY;

--
-- Name: perfis; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.perfis ENABLE ROW LEVEL SECURITY;

--
-- Name: perfis_clientes; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.perfis_clientes ENABLE ROW LEVEL SECURITY;

--
-- Name: plano_nutri_ai_usage; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.plano_nutri_ai_usage ENABLE ROW LEVEL SECURITY;

--
-- Name: planos_gerados; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.planos_gerados ENABLE ROW LEVEL SECURITY;

--
-- Name: planos_marmitas_historico planos_historico_leitura; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY planos_historico_leitura ON public.planos_marmitas_historico FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.planos_marmitas p
  WHERE (p.id = planos_marmitas_historico.plano_id))));


--
-- Name: planos_marmitas planos_leitura; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY planos_leitura ON public.planos_marmitas FOR SELECT TO authenticated USING (((cliente_id = ( SELECT auth.uid() AS uid)) OR ( SELECT public.is_viva_leve_admin() AS is_viva_leve_admin)));


--
-- Name: planos_marmitas; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.planos_marmitas ENABLE ROW LEVEL SECURITY;

--
-- Name: planos_marmitas_historico; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.planos_marmitas_historico ENABLE ROW LEVEL SECURITY;

--
-- Name: planos_requisicoes; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.planos_requisicoes ENABLE ROW LEVEL SECURITY;

--
-- Name: premium_audit; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.premium_audit ENABLE ROW LEVEL SECURITY;

--
-- Name: premium_checkouts; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.premium_checkouts ENABLE ROW LEVEL SECURITY;

--
-- Name: premium_email_outbox; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.premium_email_outbox ENABLE ROW LEVEL SECURITY;

--
-- Name: premium_email_templates; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.premium_email_templates ENABLE ROW LEVEL SECURITY;

--
-- Name: premium_grants; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.premium_grants ENABLE ROW LEVEL SECURITY;

--
-- Name: premium_import_batches; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.premium_import_batches ENABLE ROW LEVEL SECURITY;

--
-- Name: premium_import_rows; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.premium_import_rows ENABLE ROW LEVEL SECURITY;

--
-- Name: premium_checkouts premium_own_checkouts; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY premium_own_checkouts ON public.premium_checkouts FOR SELECT TO authenticated USING ((user_id = ( SELECT auth.uid() AS uid)));


--
-- Name: premium_grants premium_own_grants; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY premium_own_grants ON public.premium_grants FOR SELECT TO authenticated USING ((user_id = ( SELECT auth.uid() AS uid)));


--
-- Name: premium_resource_periods premium_own_periods; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY premium_own_periods ON public.premium_resource_periods FOR SELECT TO authenticated USING ((user_id = ( SELECT auth.uid() AS uid)));


--
-- Name: premium_partners; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.premium_partners ENABLE ROW LEVEL SECURITY;

--
-- Name: premium_payment_events; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.premium_payment_events ENABLE ROW LEVEL SECURITY;

--
-- Name: premium_pending_benefits; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.premium_pending_benefits ENABLE ROW LEVEL SECURITY;

--
-- Name: premium_plans; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.premium_plans ENABLE ROW LEVEL SECURITY;

--
-- Name: premium_resource_periods; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.premium_resource_periods ENABLE ROW LEVEL SECURITY;

--
-- Name: premium_settings; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.premium_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: premium_usage_events; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.premium_usage_events ENABLE ROW LEVEL SECURITY;

--
-- Name: produtos; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.produtos ENABLE ROW LEVEL SECURITY;

--
-- Name: produtos_imagens_backup; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.produtos_imagens_backup ENABLE ROW LEVEL SECURITY;

--
-- Name: produtos_imagens_variantes; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.produtos_imagens_variantes ENABLE ROW LEVEL SECURITY;

--
-- Name: push_subscriptions; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.push_subscriptions ENABLE ROW LEVEL SECURITY;

--
-- Name: receitas_externas; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.receitas_externas ENABLE ROW LEVEL SECURITY;

--
-- Name: regioes_atendimento; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.regioes_atendimento ENABLE ROW LEVEL SECURITY;

--
-- Name: tabela_taco; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.tabela_taco ENABLE ROW LEVEL SECURITY;

--
-- Name: trainer_plan_assignments; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.trainer_plan_assignments ENABLE ROW LEVEL SECURITY;

--
-- Name: trainer_plan_days; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.trainer_plan_days ENABLE ROW LEVEL SECURITY;

--
-- Name: trainer_plan_exercises; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.trainer_plan_exercises ENABLE ROW LEVEL SECURITY;

--
-- Name: trainer_plan_templates; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.trainer_plan_templates ENABLE ROW LEVEL SECURITY;

--
-- Name: training_day_exercises; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.training_day_exercises ENABLE ROW LEVEL SECURITY;

--
-- Name: training_days; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.training_days ENABLE ROW LEVEL SECURITY;

--
-- Name: training_plan_progress; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.training_plan_progress ENABLE ROW LEVEL SECURITY;

--
-- Name: training_plans; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.training_plans ENABLE ROW LEVEL SECURITY;

--
-- Name: training_profiles; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.training_profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: training_session_exercises; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.training_session_exercises ENABLE ROW LEVEL SECURITY;

--
-- Name: training_sessions; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.training_sessions ENABLE ROW LEVEL SECURITY;

--
-- Name: user_profiles; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.user_profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: pg_database_owner
--

GRANT USAGE ON SCHEMA public TO postgres;
GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;


--
-- Name: FUNCTION codigo_entrega(p_pedido_id bigint, p_salt uuid); Type: ACL; Schema: private; Owner: postgres
--

REVOKE ALL ON FUNCTION private.codigo_entrega(p_pedido_id bigint, p_salt uuid) FROM PUBLIC;


--
-- Name: FUNCTION despachar_purchase_meta(); Type: ACL; Schema: private; Owner: postgres
--

REVOKE ALL ON FUNCTION private.despachar_purchase_meta() FROM PUBLIC;


--
-- Name: FUNCTION enfileirar_documento_fiscal_automatico(); Type: ACL; Schema: private; Owner: postgres
--

REVOKE ALL ON FUNCTION private.enfileirar_documento_fiscal_automatico() FROM PUBLIC;


--
-- Name: FUNCTION hash_codigo_entrega(p_codigo text, p_salt uuid); Type: ACL; Schema: private; Owner: postgres
--

REVOKE ALL ON FUNCTION private.hash_codigo_entrega(p_codigo text, p_salt uuid) FROM PUBLIC;


--
-- Name: FUNCTION marketing_has_any_role(required_roles text[]); Type: ACL; Schema: private; Owner: postgres
--

REVOKE ALL ON FUNCTION private.marketing_has_any_role(required_roles text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION private.marketing_has_any_role(required_roles text[]) TO authenticated;


--
-- Name: FUNCTION marketing_seed_daily_engagement_suggestions(p_date date); Type: ACL; Schema: private; Owner: postgres
--

REVOKE ALL ON FUNCTION private.marketing_seed_daily_engagement_suggestions(p_date date) FROM PUBLIC;


--
-- Name: FUNCTION montar_snapshot_documento_fiscal(p_pedido_id bigint); Type: ACL; Schema: private; Owner: postgres
--

REVOKE ALL ON FUNCTION private.montar_snapshot_documento_fiscal(p_pedido_id bigint) FROM PUBLIC;


--
-- Name: FUNCTION notificar_novo_pedido_admin(); Type: ACL; Schema: private; Owner: postgres
--

REVOKE ALL ON FUNCTION private.notificar_novo_pedido_admin() FROM PUBLIC;


--
-- Name: FUNCTION registrar_criacao_documento_fiscal(); Type: ACL; Schema: private; Owner: postgres
--

REVOKE ALL ON FUNCTION private.registrar_criacao_documento_fiscal() FROM PUBLIC;


--
-- Name: FUNCTION registrar_purchase_analytics(); Type: ACL; Schema: private; Owner: postgres
--

REVOKE ALL ON FUNCTION private.registrar_purchase_analytics() FROM PUBLIC;


--
-- Name: FUNCTION admin_salvar_perfis_usuario(p_ator_id uuid, p_usuario_id uuid, p_nome text, p_telefone text, p_observacoes text, p_perfis text[]); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.admin_salvar_perfis_usuario(p_ator_id uuid, p_usuario_id uuid, p_nome text, p_telefone text, p_observacoes text, p_perfis text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_salvar_perfis_usuario(p_ator_id uuid, p_usuario_id uuid, p_nome text, p_telefone text, p_observacoes text, p_perfis text[]) TO service_role;


--
-- Name: FUNCTION aplicar_credito_pedido(p_pedido_id text, p_chave text, p_cliente_id uuid, p_cliente_email text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.aplicar_credito_pedido(p_pedido_id text, p_chave text, p_cliente_id uuid, p_cliente_email text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.aplicar_credito_pedido(p_pedido_id text, p_chave text, p_cliente_id uuid, p_cliente_email text) TO service_role;


--
-- Name: FUNCTION assign_trainer_plan(target_template_id uuid, target_emails text[]); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.assign_trainer_plan(target_template_id uuid, target_emails text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.assign_trainer_plan(target_template_id uuid, target_emails text[]) TO authenticated;
GRANT ALL ON FUNCTION public.assign_trainer_plan(target_template_id uuid, target_emails text[]) TO service_role;


--
-- Name: FUNCTION ativar_plano_voucher_operacional(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.ativar_plano_voucher_operacional() FROM PUBLIC;
GRANT ALL ON FUNCTION public.ativar_plano_voucher_operacional() TO service_role;


--
-- Name: FUNCTION atribuir_entregador_pedido(p_pedido_id bigint, p_entregador_id uuid, p_observacoes text, p_janela text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.atribuir_entregador_pedido(p_pedido_id bigint, p_entregador_id uuid, p_observacoes text, p_janela text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.atribuir_entregador_pedido(p_pedido_id bigint, p_entregador_id uuid, p_observacoes text, p_janela text) TO authenticated;
GRANT ALL ON FUNCTION public.atribuir_entregador_pedido(p_pedido_id bigint, p_entregador_id uuid, p_observacoes text, p_janela text) TO service_role;


--
-- Name: FUNCTION atualizar_saldo_status_plano(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.atualizar_saldo_status_plano() FROM PUBLIC;
GRANT ALL ON FUNCTION public.atualizar_saldo_status_plano() TO service_role;


--
-- Name: FUNCTION atualizar_updated_at_empresa(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.atualizar_updated_at_empresa() TO anon;
GRANT ALL ON FUNCTION public.atualizar_updated_at_empresa() TO authenticated;
GRANT ALL ON FUNCTION public.atualizar_updated_at_empresa() TO service_role;


--
-- Name: FUNCTION auditar_pedido_entrega(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.auditar_pedido_entrega() FROM PUBLIC;
GRANT ALL ON FUNCTION public.auditar_pedido_entrega() TO service_role;


--
-- Name: FUNCTION baixar_estoque_entrega_plano(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.baixar_estoque_entrega_plano() FROM PUBLIC;
GRANT ALL ON FUNCTION public.baixar_estoque_entrega_plano() TO service_role;


--
-- Name: FUNCTION bootstrap_push_secrets(p_public text, p_private text, p_cron text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.bootstrap_push_secrets(p_public text, p_private text, p_cron text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.bootstrap_push_secrets(p_public text, p_private text, p_cron text) TO service_role;


--
-- Name: FUNCTION can_manage_training(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.can_manage_training() FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_manage_training() TO authenticated;
GRANT ALL ON FUNCTION public.can_manage_training() TO service_role;


--
-- Name: FUNCTION cancelar_lancamento_financeiro(p_lancamento_id uuid); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.cancelar_lancamento_financeiro(p_lancamento_id uuid) TO anon;
GRANT ALL ON FUNCTION public.cancelar_lancamento_financeiro(p_lancamento_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.cancelar_lancamento_financeiro(p_lancamento_id uuid) TO service_role;


--
-- Name: FUNCTION cancelar_pedido_nao_pago_admin(p_pedido_id bigint, p_motivo text, p_gateway_result jsonb); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.cancelar_pedido_nao_pago_admin(p_pedido_id bigint, p_motivo text, p_gateway_result jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.cancelar_pedido_nao_pago_admin(p_pedido_id bigint, p_motivo text, p_gateway_result jsonb) TO authenticated;
GRANT ALL ON FUNCTION public.cancelar_pedido_nao_pago_admin(p_pedido_id bigint, p_motivo text, p_gateway_result jsonb) TO service_role;


--
-- Name: FUNCTION canonicalizar_regiao_perfil(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.canonicalizar_regiao_perfil() TO anon;
GRANT ALL ON FUNCTION public.canonicalizar_regiao_perfil() TO authenticated;
GRANT ALL ON FUNCTION public.canonicalizar_regiao_perfil() TO service_role;


--
-- Name: FUNCTION claim_due_notification_schedules(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.claim_due_notification_schedules() FROM PUBLIC;
GRANT ALL ON FUNCTION public.claim_due_notification_schedules() TO service_role;


--
-- Name: FUNCTION completar_uf_endereco_pedido(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.completar_uf_endereco_pedido() TO anon;
GRANT ALL ON FUNCTION public.completar_uf_endereco_pedido() TO authenticated;
GRANT ALL ON FUNCTION public.completar_uf_endereco_pedido() TO service_role;


--
-- Name: FUNCTION confirmar_entrega_pelo_admin(p_pedido_id bigint, p_observacao text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.confirmar_entrega_pelo_admin(p_pedido_id bigint, p_observacao text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.confirmar_entrega_pelo_admin(p_pedido_id bigint, p_observacao text) TO authenticated;
GRANT ALL ON FUNCTION public.confirmar_entrega_pelo_admin(p_pedido_id bigint, p_observacao text) TO service_role;


--
-- Name: FUNCTION confirmar_entrega_pelo_cliente(p_pedido_id bigint); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.confirmar_entrega_pelo_cliente(p_pedido_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.confirmar_entrega_pelo_cliente(p_pedido_id bigint) TO authenticated;
GRANT ALL ON FUNCTION public.confirmar_entrega_pelo_cliente(p_pedido_id bigint) TO service_role;


--
-- Name: FUNCTION confirmar_entrega_por_codigo(p_pedido_id bigint, p_codigo text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.confirmar_entrega_por_codigo(p_pedido_id bigint, p_codigo text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.confirmar_entrega_por_codigo(p_pedido_id bigint, p_codigo text) TO authenticated;
GRANT ALL ON FUNCTION public.confirmar_entrega_por_codigo(p_pedido_id bigint, p_codigo text) TO service_role;


--
-- Name: FUNCTION criar_documento_fiscal_manual(p_pedido_id bigint, p_tipo_documento text, p_administrador_id uuid); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.criar_documento_fiscal_manual(p_pedido_id bigint, p_tipo_documento text, p_administrador_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.criar_documento_fiscal_manual(p_pedido_id bigint, p_tipo_documento text, p_administrador_id uuid) TO service_role;


--
-- Name: FUNCTION criar_lancamento_financeiro(p_tipo text, p_categoria_id uuid, p_centro_custo_id uuid, p_fornecedor_id uuid, p_descricao text, p_numero_documento text, p_data_compra date, p_primeiro_vencimento date, p_data_pagamento date, p_valor_total numeric, p_forma_pagamento text, p_condicao_pagamento text, p_quantidade_parcelas integer, p_status text, p_observacoes text, p_anexo_path text, p_recorrente boolean, p_frequencia_recorrencia text); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.criar_lancamento_financeiro(p_tipo text, p_categoria_id uuid, p_centro_custo_id uuid, p_fornecedor_id uuid, p_descricao text, p_numero_documento text, p_data_compra date, p_primeiro_vencimento date, p_data_pagamento date, p_valor_total numeric, p_forma_pagamento text, p_condicao_pagamento text, p_quantidade_parcelas integer, p_status text, p_observacoes text, p_anexo_path text, p_recorrente boolean, p_frequencia_recorrencia text) TO anon;
GRANT ALL ON FUNCTION public.criar_lancamento_financeiro(p_tipo text, p_categoria_id uuid, p_centro_custo_id uuid, p_fornecedor_id uuid, p_descricao text, p_numero_documento text, p_data_compra date, p_primeiro_vencimento date, p_data_pagamento date, p_valor_total numeric, p_forma_pagamento text, p_condicao_pagamento text, p_quantidade_parcelas integer, p_status text, p_observacoes text, p_anexo_path text, p_recorrente boolean, p_frequencia_recorrencia text) TO authenticated;
GRANT ALL ON FUNCTION public.criar_lancamento_financeiro(p_tipo text, p_categoria_id uuid, p_centro_custo_id uuid, p_fornecedor_id uuid, p_descricao text, p_numero_documento text, p_data_compra date, p_primeiro_vencimento date, p_data_pagamento date, p_valor_total numeric, p_forma_pagamento text, p_condicao_pagamento text, p_quantidade_parcelas integer, p_status text, p_observacoes text, p_anexo_path text, p_recorrente boolean, p_frequencia_recorrencia text) TO service_role;


--
-- Name: FUNCTION criar_pedido_com_planos(p_itens jsonb, p_metodo text, p_bandeira text, p_cupom_id uuid, p_idempotencia uuid); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.criar_pedido_com_planos(p_itens jsonb, p_metodo text, p_bandeira text, p_cupom_id uuid, p_idempotencia uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.criar_pedido_com_planos(p_itens jsonb, p_metodo text, p_bandeira text, p_cupom_id uuid, p_idempotencia uuid) TO authenticated;
GRANT ALL ON FUNCTION public.criar_pedido_com_planos(p_itens jsonb, p_metodo text, p_bandeira text, p_cupom_id uuid, p_idempotencia uuid) TO service_role;


--
-- Name: FUNCTION entrega_ator_tipo(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.entrega_ator_tipo() FROM PUBLIC;
GRANT ALL ON FUNCTION public.entrega_ator_tipo() TO service_role;


--
-- Name: FUNCTION finalizar_credito_pedido(p_pedido_id text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.finalizar_credito_pedido(p_pedido_id text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.finalizar_credito_pedido(p_pedido_id text) TO service_role;


--
-- Name: FUNCTION finalizar_cupom_pedido(p_pedido_id text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.finalizar_cupom_pedido(p_pedido_id text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.finalizar_cupom_pedido(p_pedido_id text) TO service_role;


--
-- Name: FUNCTION financeiro_atualizar_timestamp(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.financeiro_atualizar_timestamp() TO anon;
GRANT ALL ON FUNCTION public.financeiro_atualizar_timestamp() TO authenticated;
GRANT ALL ON FUNCTION public.financeiro_atualizar_timestamp() TO service_role;


--
-- Name: FUNCTION financeiro_sincronizar_status_lancamento(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.financeiro_sincronizar_status_lancamento() TO anon;
GRANT ALL ON FUNCTION public.financeiro_sincronizar_status_lancamento() TO authenticated;
GRANT ALL ON FUNCTION public.financeiro_sincronizar_status_lancamento() TO service_role;


--
-- Name: FUNCTION gerenciar_entrega_admin(p_pedido_id bigint, p_acao text, p_observacao text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.gerenciar_entrega_admin(p_pedido_id bigint, p_acao text, p_observacao text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.gerenciar_entrega_admin(p_pedido_id bigint, p_acao text, p_observacao text) TO authenticated;
GRANT ALL ON FUNCTION public.gerenciar_entrega_admin(p_pedido_id bigint, p_acao text, p_observacao text) TO service_role;


--
-- Name: FUNCTION gerenciar_plano_marmitas(p_plano_id uuid, p_acao text, p_entrega_id bigint, p_data date, p_motivo text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.gerenciar_plano_marmitas(p_plano_id uuid, p_acao text, p_entrega_id bigint, p_data date, p_motivo text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.gerenciar_plano_marmitas(p_plano_id uuid, p_acao text, p_entrega_id bigint, p_data date, p_motivo text) TO authenticated;
GRANT ALL ON FUNCTION public.gerenciar_plano_marmitas(p_plano_id uuid, p_acao text, p_entrega_id bigint, p_data date, p_motivo text) TO service_role;


--
-- Name: FUNCTION gerenciar_reserva_pagamento_kit(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.gerenciar_reserva_pagamento_kit() FROM PUBLIC;
GRANT ALL ON FUNCTION public.gerenciar_reserva_pagamento_kit() TO service_role;


--
-- Name: FUNCTION get_access_options(lookup_email text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.get_access_options(lookup_email text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_access_options(lookup_email text) TO anon;
GRANT ALL ON FUNCTION public.get_access_options(lookup_email text) TO authenticated;
GRANT ALL ON FUNCTION public.get_access_options(lookup_email text) TO service_role;


--
-- Name: FUNCTION get_push_secrets(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.get_push_secrets() FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_push_secrets() TO service_role;


--
-- Name: FUNCTION has_viva_leve_role(required_role text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.has_viva_leve_role(required_role text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.has_viva_leve_role(required_role text) TO authenticated;
GRANT ALL ON FUNCTION public.has_viva_leve_role(required_role text) TO service_role;


--
-- Name: FUNCTION iniciar_entrega_pedido(p_pedido_id bigint); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.iniciar_entrega_pedido(p_pedido_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.iniciar_entrega_pedido(p_pedido_id bigint) TO authenticated;
GRANT ALL ON FUNCTION public.iniciar_entrega_pedido(p_pedido_id bigint) TO service_role;


--
-- Name: FUNCTION is_viva_leve_admin(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.is_viva_leve_admin() TO anon;
GRANT ALL ON FUNCTION public.is_viva_leve_admin() TO authenticated;
GRANT ALL ON FUNCTION public.is_viva_leve_admin() TO service_role;


--
-- Name: FUNCTION is_viva_leve_delivery(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.is_viva_leve_delivery() FROM PUBLIC;
GRANT ALL ON FUNCTION public.is_viva_leve_delivery() TO authenticated;
GRANT ALL ON FUNCTION public.is_viva_leve_delivery() TO service_role;


--
-- Name: FUNCTION is_viva_leve_trainer(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.is_viva_leve_trainer() FROM PUBLIC;
GRANT ALL ON FUNCTION public.is_viva_leve_trainer() TO authenticated;
GRANT ALL ON FUNCTION public.is_viva_leve_trainer() TO service_role;


--
-- Name: FUNCTION liberar_credito_pedido(p_pedido_id text, p_cliente_id uuid); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.liberar_credito_pedido(p_pedido_id text, p_cliente_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.liberar_credito_pedido(p_pedido_id text, p_cliente_id uuid) TO service_role;


--
-- Name: FUNCTION liberar_reserva_estoque_kit_entrega(p_pedido_entrega_id bigint); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.liberar_reserva_estoque_kit_entrega(p_pedido_entrega_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.liberar_reserva_estoque_kit_entrega(p_pedido_entrega_id bigint) TO service_role;


--
-- Name: FUNCTION liberar_reservas_estoque_kit_pedido(p_pedido_id bigint); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.liberar_reservas_estoque_kit_pedido(p_pedido_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.liberar_reservas_estoque_kit_pedido(p_pedido_id bigint) TO service_role;


--
-- Name: FUNCTION listar_minhas_entregas(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.listar_minhas_entregas() FROM PUBLIC;
GRANT ALL ON FUNCTION public.listar_minhas_entregas() TO authenticated;
GRANT ALL ON FUNCTION public.listar_minhas_entregas() TO service_role;


--
-- Name: FUNCTION marcar_parcela_financeira_paga(p_parcela_id uuid, p_data_pagamento date, p_forma_pagamento text); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.marcar_parcela_financeira_paga(p_parcela_id uuid, p_data_pagamento date, p_forma_pagamento text) TO anon;
GRANT ALL ON FUNCTION public.marcar_parcela_financeira_paga(p_parcela_id uuid, p_data_pagamento date, p_forma_pagamento text) TO authenticated;
GRANT ALL ON FUNCTION public.marcar_parcela_financeira_paga(p_parcela_id uuid, p_data_pagamento date, p_forma_pagamento text) TO service_role;


--
-- Name: TABLE marketing_ai_usage; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_ai_usage TO service_role;
GRANT SELECT ON TABLE public.marketing_ai_usage TO authenticated;


--
-- Name: FUNCTION marketing_ai_finalize_cost(p_idempotency_key text, p_input_tokens bigint, p_cached_input_tokens bigint, p_output_tokens bigint, p_images_generated integer, p_estimated_cost_usd numeric, p_input_price numeric, p_cached_input_price numeric, p_output_price numeric, p_image_unit_price numeric, p_provider_request_id text, p_response_snapshot jsonb, p_metadata jsonb); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.marketing_ai_finalize_cost(p_idempotency_key text, p_input_tokens bigint, p_cached_input_tokens bigint, p_output_tokens bigint, p_images_generated integer, p_estimated_cost_usd numeric, p_input_price numeric, p_cached_input_price numeric, p_output_price numeric, p_image_unit_price numeric, p_provider_request_id text, p_response_snapshot jsonb, p_metadata jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.marketing_ai_finalize_cost(p_idempotency_key text, p_input_tokens bigint, p_cached_input_tokens bigint, p_output_tokens bigint, p_images_generated integer, p_estimated_cost_usd numeric, p_input_price numeric, p_cached_input_price numeric, p_output_price numeric, p_image_unit_price numeric, p_provider_request_id text, p_response_snapshot jsonb, p_metadata jsonb) TO service_role;


--
-- Name: FUNCTION marketing_ai_release_cost(p_idempotency_key text, p_reason text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.marketing_ai_release_cost(p_idempotency_key text, p_reason text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.marketing_ai_release_cost(p_idempotency_key text, p_reason text) TO service_role;


--
-- Name: FUNCTION marketing_ai_reserve_cost(p_idempotency_key text, p_endpoint text, p_operation text, p_model text, p_reserved_cost_usd numeric, p_actor_email text, p_generation_batch_id uuid, p_content_id uuid, p_card_id uuid, p_generation_job_id uuid, p_metadata jsonb); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.marketing_ai_reserve_cost(p_idempotency_key text, p_endpoint text, p_operation text, p_model text, p_reserved_cost_usd numeric, p_actor_email text, p_generation_batch_id uuid, p_content_id uuid, p_card_id uuid, p_generation_job_id uuid, p_metadata jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.marketing_ai_reserve_cost(p_idempotency_key text, p_endpoint text, p_operation text, p_model text, p_reserved_cost_usd numeric, p_actor_email text, p_generation_batch_id uuid, p_content_id uuid, p_card_id uuid, p_generation_job_id uuid, p_metadata jsonb) TO service_role;


--
-- Name: FUNCTION marketing_capture_content_history(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.marketing_capture_content_history() TO anon;
GRANT ALL ON FUNCTION public.marketing_capture_content_history() TO authenticated;
GRANT ALL ON FUNCTION public.marketing_capture_content_history() TO service_role;


--
-- Name: TABLE marketing_contents; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_contents TO authenticated;
GRANT ALL ON TABLE public.marketing_contents TO service_role;


--
-- Name: FUNCTION marketing_claim_due_content(p_limit integer); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.marketing_claim_due_content(p_limit integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.marketing_claim_due_content(p_limit integer) TO service_role;


--
-- Name: FUNCTION marketing_get_scheduler_secret(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.marketing_get_scheduler_secret() FROM PUBLIC;
GRANT ALL ON FUNCTION public.marketing_get_scheduler_secret() TO service_role;


--
-- Name: FUNCTION marketing_reschedule_content(p_content_id uuid, p_new_planned_at timestamp with time zone, p_expected_revision integer); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.marketing_reschedule_content(p_content_id uuid, p_new_planned_at timestamp with time zone, p_expected_revision integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.marketing_reschedule_content(p_content_id uuid, p_new_planned_at timestamp with time zone, p_expected_revision integer) TO authenticated;
GRANT ALL ON FUNCTION public.marketing_reschedule_content(p_content_id uuid, p_new_planned_at timestamp with time zone, p_expected_revision integer) TO service_role;


--
-- Name: FUNCTION marketing_validate_content_transition(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.marketing_validate_content_transition() TO anon;
GRANT ALL ON FUNCTION public.marketing_validate_content_transition() TO authenticated;
GRANT ALL ON FUNCTION public.marketing_validate_content_transition() TO service_role;


--
-- Name: FUNCTION normalizar_credito_pagamento(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.normalizar_credito_pagamento() TO anon;
GRANT ALL ON FUNCTION public.normalizar_credito_pagamento() TO authenticated;
GRANT ALL ON FUNCTION public.normalizar_credito_pagamento() TO service_role;


--
-- Name: FUNCTION normalizar_financeiro_pedido_online(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.normalizar_financeiro_pedido_online() FROM PUBLIC;
GRANT ALL ON FUNCTION public.normalizar_financeiro_pedido_online() TO service_role;


--
-- Name: FUNCTION normalizar_regiao_atendimento(valor text); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.normalizar_regiao_atendimento(valor text) TO anon;
GRANT ALL ON FUNCTION public.normalizar_regiao_atendimento(valor text) TO authenticated;
GRANT ALL ON FUNCTION public.normalizar_regiao_atendimento(valor text) TO service_role;


--
-- Name: FUNCTION normalizar_voucher_operacional(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.normalizar_voucher_operacional() FROM PUBLIC;
GRANT ALL ON FUNCTION public.normalizar_voucher_operacional() TO service_role;


--
-- Name: FUNCTION obter_codigo_entrega_cliente(p_pedido_id bigint); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.obter_codigo_entrega_cliente(p_pedido_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.obter_codigo_entrega_cliente(p_pedido_id bigint) TO authenticated;
GRANT ALL ON FUNCTION public.obter_codigo_entrega_cliente(p_pedido_id bigint) TO service_role;


--
-- Name: FUNCTION plano_nutri_ai_claim(p_requisicao_id uuid, p_user_id uuid, p_idempotency_key text, p_model text, p_reserved_cost_usd numeric); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.plano_nutri_ai_claim(p_requisicao_id uuid, p_user_id uuid, p_idempotency_key text, p_model text, p_reserved_cost_usd numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION public.plano_nutri_ai_claim(p_requisicao_id uuid, p_user_id uuid, p_idempotency_key text, p_model text, p_reserved_cost_usd numeric) TO service_role;


--
-- Name: FUNCTION plano_nutri_ai_finalize(p_log_id uuid, p_status text, p_result text, p_fallback_reason text, p_input_tokens bigint, p_cached_input_tokens bigint, p_output_tokens bigint, p_estimated_cost_usd numeric, p_provider_request_id text, p_response_snapshot jsonb); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.plano_nutri_ai_finalize(p_log_id uuid, p_status text, p_result text, p_fallback_reason text, p_input_tokens bigint, p_cached_input_tokens bigint, p_output_tokens bigint, p_estimated_cost_usd numeric, p_provider_request_id text, p_response_snapshot jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.plano_nutri_ai_finalize(p_log_id uuid, p_status text, p_result text, p_fallback_reason text, p_input_tokens bigint, p_cached_input_tokens bigint, p_output_tokens bigint, p_estimated_cost_usd numeric, p_provider_request_id text, p_response_snapshot jsonb) TO service_role;


--
-- Name: FUNCTION pode_ver_historico_entrega(p_pedido_id bigint); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.pode_ver_historico_entrega(p_pedido_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.pode_ver_historico_entrega(p_pedido_id bigint) TO service_role;
GRANT ALL ON FUNCTION public.pode_ver_historico_entrega(p_pedido_id bigint) TO authenticated;


--
-- Name: FUNCTION premium_activate_pending(p_user_id uuid, p_email text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.premium_activate_pending(p_user_id uuid, p_email text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.premium_activate_pending(p_user_id uuid, p_email text) TO service_role;


--
-- Name: FUNCTION premium_admin_save_plan(p_actor_id uuid, p_data jsonb); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.premium_admin_save_plan(p_actor_id uuid, p_data jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.premium_admin_save_plan(p_actor_id uuid, p_data jsonb) TO service_role;


--
-- Name: FUNCTION premium_grant_access(p_user_id uuid, p_plan_id uuid, p_duration_days integer, p_source_type text, p_source_id text, p_idempotency_key text, p_actor_id uuid, p_reason text, p_partner_id uuid); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.premium_grant_access(p_user_id uuid, p_plan_id uuid, p_duration_days integer, p_source_type text, p_source_id text, p_idempotency_key text, p_actor_id uuid, p_reason text, p_partner_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.premium_grant_access(p_user_id uuid, p_plan_id uuid, p_duration_days integer, p_source_type text, p_source_id text, p_idempotency_key text, p_actor_id uuid, p_reason text, p_partner_id uuid) TO service_role;


--
-- Name: FUNCTION premium_has_access(p_resource text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.premium_has_access(p_resource text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.premium_has_access(p_resource text) TO authenticated;
GRANT ALL ON FUNCTION public.premium_has_access(p_resource text) TO service_role;


--
-- Name: FUNCTION premium_record_change(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.premium_record_change() FROM PUBLIC;
GRANT ALL ON FUNCTION public.premium_record_change() TO service_role;


--
-- Name: FUNCTION premium_record_payment(p_checkout_id uuid, p_payment_id text, p_status text, p_amount_cents integer, p_detail text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.premium_record_payment(p_checkout_id uuid, p_payment_id text, p_status text, p_amount_cents integer, p_detail text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.premium_record_payment(p_checkout_id uuid, p_payment_id text, p_status text, p_amount_cents integer, p_detail text) TO service_role;


--
-- Name: FUNCTION preparar_codigo_status_entrega(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.preparar_codigo_status_entrega() FROM PUBLIC;
GRANT ALL ON FUNCTION public.preparar_codigo_status_entrega() TO service_role;


--
-- Name: FUNCTION preparar_pagamento_plano(p_pedido_id bigint, p_meio text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.preparar_pagamento_plano(p_pedido_id bigint, p_meio text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.preparar_pagamento_plano(p_pedido_id bigint, p_meio text) TO service_role;


--
-- Name: FUNCTION processar_pagamento_pedido_cielo(p_pedido_id text, p_payment_id text, p_tid text, p_cielo_status integer, p_return_code text, p_return_message text, p_pagamento_status text, p_status_pedido text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.processar_pagamento_pedido_cielo(p_pedido_id text, p_payment_id text, p_tid text, p_cielo_status integer, p_return_code text, p_return_message text, p_pagamento_status text, p_status_pedido text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.processar_pagamento_pedido_cielo(p_pedido_id text, p_payment_id text, p_tid text, p_cielo_status integer, p_return_code text, p_return_message text, p_pagamento_status text, p_status_pedido text) TO service_role;


--
-- Name: FUNCTION processar_pagamento_pedido_mp(p_pedido_id text, p_payment_id text, p_pagamento_status text, p_status_pedido text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.processar_pagamento_pedido_mp(p_pedido_id text, p_payment_id text, p_pagamento_status text, p_status_pedido text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.processar_pagamento_pedido_mp(p_pedido_id text, p_payment_id text, p_pagamento_status text, p_status_pedido text) TO service_role;


--
-- Name: FUNCTION proteger_pedido_plano(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.proteger_pedido_plano() FROM PUBLIC;
GRANT ALL ON FUNCTION public.proteger_pedido_plano() TO service_role;


--
-- Name: FUNCTION reagendar_entrega_admin(p_pedido_id bigint, p_data date, p_observacao text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.reagendar_entrega_admin(p_pedido_id bigint, p_data date, p_observacao text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.reagendar_entrega_admin(p_pedido_id bigint, p_data date, p_observacao text) TO authenticated;
GRANT ALL ON FUNCTION public.reagendar_entrega_admin(p_pedido_id bigint, p_data date, p_observacao text) TO service_role;


--
-- Name: FUNCTION registrar_data_pagamento_pedido(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.registrar_data_pagamento_pedido() TO anon;
GRANT ALL ON FUNCTION public.registrar_data_pagamento_pedido() TO authenticated;
GRANT ALL ON FUNCTION public.registrar_data_pagamento_pedido() TO service_role;


--
-- Name: FUNCTION registrar_fallback_plano_nutri_ai(p_requisicao_id uuid, p_reason text, p_result text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.registrar_fallback_plano_nutri_ai(p_requisicao_id uuid, p_reason text, p_result text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.registrar_fallback_plano_nutri_ai(p_requisicao_id uuid, p_reason text, p_result text) TO authenticated;
GRANT ALL ON FUNCTION public.registrar_fallback_plano_nutri_ai(p_requisicao_id uuid, p_reason text, p_result text) TO service_role;


--
-- Name: FUNCTION registrar_voucher_plano(p_entrega_id bigint, p_aprovado boolean, p_referencia text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.registrar_voucher_plano(p_entrega_id bigint, p_aprovado boolean, p_referencia text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.registrar_voucher_plano(p_entrega_id bigint, p_aprovado boolean, p_referencia text) TO authenticated;
GRANT ALL ON FUNCTION public.registrar_voucher_plano(p_entrega_id bigint, p_aprovado boolean, p_referencia text) TO service_role;


--
-- Name: FUNCTION reservar_estoque_entrega_voucher(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.reservar_estoque_entrega_voucher() FROM PUBLIC;
GRANT ALL ON FUNCTION public.reservar_estoque_entrega_voucher() TO service_role;


--
-- Name: FUNCTION reservar_estoque_kit_pedido(p_pedido_id bigint); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.reservar_estoque_kit_pedido(p_pedido_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.reservar_estoque_kit_pedido(p_pedido_id bigint) TO service_role;


--
-- Name: FUNCTION respond_trainer_plan_assignment(target_assignment_id uuid, response text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.respond_trainer_plan_assignment(target_assignment_id uuid, response text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.respond_trainer_plan_assignment(target_assignment_id uuid, response text) TO authenticated;
GRANT ALL ON FUNCTION public.respond_trainer_plan_assignment(target_assignment_id uuid, response text) TO service_role;


--
-- Name: FUNCTION resumo_plano_nutri_ai_semana(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.resumo_plano_nutri_ai_semana() FROM PUBLIC;
GRANT ALL ON FUNCTION public.resumo_plano_nutri_ai_semana() TO authenticated;
GRANT ALL ON FUNCTION public.resumo_plano_nutri_ai_semana() TO service_role;


--
-- Name: FUNCTION salvar_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_user_agent text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.salvar_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_user_agent text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.salvar_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_user_agent text) TO authenticated;
GRANT ALL ON FUNCTION public.salvar_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_user_agent text) TO service_role;


--
-- Name: FUNCTION salvar_push_token_nativo(p_token text, p_plataforma text, p_device_info text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.salvar_push_token_nativo(p_token text, p_plataforma text, p_device_info text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.salvar_push_token_nativo(p_token text, p_plataforma text, p_device_info text) TO authenticated;
GRANT ALL ON FUNCTION public.salvar_push_token_nativo(p_token text, p_plataforma text, p_device_info text) TO service_role;


--
-- Name: FUNCTION save_trainer_plan(plan_payload jsonb); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.save_trainer_plan(plan_payload jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_trainer_plan(plan_payload jsonb) TO authenticated;
GRANT ALL ON FUNCTION public.save_trainer_plan(plan_payload jsonb) TO service_role;


--
-- Name: FUNCTION set_atualizado_em(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.set_atualizado_em() TO anon;
GRANT ALL ON FUNCTION public.set_atualizado_em() TO authenticated;
GRANT ALL ON FUNCTION public.set_atualizado_em() TO service_role;


--
-- Name: FUNCTION touch_notification_schedule(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.touch_notification_schedule() FROM PUBLIC;
GRANT ALL ON FUNCTION public.touch_notification_schedule() TO service_role;


--
-- Name: FUNCTION update_pedidos_updated_at(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.update_pedidos_updated_at() TO anon;
GRANT ALL ON FUNCTION public.update_pedidos_updated_at() TO authenticated;
GRANT ALL ON FUNCTION public.update_pedidos_updated_at() TO service_role;


--
-- Name: FUNCTION update_user_profiles_updated_at(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.update_user_profiles_updated_at() TO anon;
GRANT ALL ON FUNCTION public.update_user_profiles_updated_at() TO authenticated;
GRANT ALL ON FUNCTION public.update_user_profiles_updated_at() TO service_role;


--
-- Name: FUNCTION validar_config_planos(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.validar_config_planos() FROM PUBLIC;
GRANT ALL ON FUNCTION public.validar_config_planos() TO service_role;


--
-- Name: FUNCTION validar_estoque_itens_pedido(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.validar_estoque_itens_pedido() TO anon;
GRANT ALL ON FUNCTION public.validar_estoque_itens_pedido() TO authenticated;
GRANT ALL ON FUNCTION public.validar_estoque_itens_pedido() TO service_role;


--
-- Name: FUNCTION validar_limites_estoque_produto(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.validar_limites_estoque_produto() FROM PUBLIC;
GRANT ALL ON FUNCTION public.validar_limites_estoque_produto() TO service_role;


--
-- Name: FUNCTION validar_produto_plano(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.validar_produto_plano() FROM PUBLIC;
GRANT ALL ON FUNCTION public.validar_produto_plano() TO service_role;


--
-- Name: TABLE admin_usuario_roles; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.admin_usuario_roles TO anon;
GRANT ALL ON TABLE public.admin_usuario_roles TO authenticated;
GRANT ALL ON TABLE public.admin_usuario_roles TO service_role;


--
-- Name: TABLE admin_usuarios; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.admin_usuarios TO anon;
GRANT ALL ON TABLE public.admin_usuarios TO authenticated;
GRANT ALL ON TABLE public.admin_usuarios TO service_role;


--
-- Name: TABLE app_config; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.app_config TO anon;
GRANT ALL ON TABLE public.app_config TO authenticated;
GRANT ALL ON TABLE public.app_config TO service_role;


--
-- Name: TABLE canais_loja; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.canais_loja TO anon;
GRANT ALL ON TABLE public.canais_loja TO authenticated;
GRANT ALL ON TABLE public.canais_loja TO service_role;


--
-- Name: TABLE compras_insumos; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.compras_insumos TO anon;
GRANT ALL ON TABLE public.compras_insumos TO authenticated;
GRANT ALL ON TABLE public.compras_insumos TO service_role;


--
-- Name: SEQUENCE compras_insumos_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.compras_insumos_id_seq TO anon;
GRANT ALL ON SEQUENCE public.compras_insumos_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.compras_insumos_id_seq TO service_role;


--
-- Name: TABLE creditos_pagamento; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.creditos_pagamento TO anon;
GRANT ALL ON TABLE public.creditos_pagamento TO authenticated;
GRANT ALL ON TABLE public.creditos_pagamento TO service_role;


--
-- Name: SEQUENCE creditos_pagamento_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.creditos_pagamento_id_seq TO anon;
GRANT ALL ON SEQUENCE public.creditos_pagamento_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.creditos_pagamento_id_seq TO service_role;


--
-- Name: TABLE creditos_pagamento_movimentos; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.creditos_pagamento_movimentos TO anon;
GRANT ALL ON TABLE public.creditos_pagamento_movimentos TO authenticated;
GRANT ALL ON TABLE public.creditos_pagamento_movimentos TO service_role;


--
-- Name: SEQUENCE creditos_pagamento_movimentos_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.creditos_pagamento_movimentos_id_seq TO anon;
GRANT ALL ON SEQUENCE public.creditos_pagamento_movimentos_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.creditos_pagamento_movimentos_id_seq TO service_role;


--
-- Name: TABLE cupons_desconto; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.cupons_desconto TO anon;
GRANT ALL ON TABLE public.cupons_desconto TO authenticated;
GRANT ALL ON TABLE public.cupons_desconto TO service_role;


--
-- Name: TABLE diario_dieta; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.diario_dieta TO anon;
GRANT ALL ON TABLE public.diario_dieta TO authenticated;
GRANT ALL ON TABLE public.diario_dieta TO service_role;


--
-- Name: SEQUENCE diario_dieta_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.diario_dieta_id_seq TO anon;
GRANT ALL ON SEQUENCE public.diario_dieta_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.diario_dieta_id_seq TO service_role;


--
-- Name: TABLE documentos_fiscais; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.documentos_fiscais TO service_role;
GRANT SELECT ON TABLE public.documentos_fiscais TO authenticated;


--
-- Name: TABLE empresa_auditoria; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.empresa_auditoria TO anon;
GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.empresa_auditoria TO authenticated;
GRANT ALL ON TABLE public.empresa_auditoria TO service_role;


--
-- Name: SEQUENCE empresa_auditoria_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.empresa_auditoria_id_seq TO anon;
GRANT ALL ON SEQUENCE public.empresa_auditoria_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.empresa_auditoria_id_seq TO service_role;


--
-- Name: TABLE empresas; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.empresas TO anon;
GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.empresas TO authenticated;
GRANT ALL ON TABLE public.empresas TO service_role;


--
-- Name: TABLE entregas_historico; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.entregas_historico TO authenticated;
GRANT ALL ON TABLE public.entregas_historico TO service_role;


--
-- Name: SEQUENCE entregas_historico_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.entregas_historico_id_seq TO anon;
GRANT ALL ON SEQUENCE public.entregas_historico_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.entregas_historico_id_seq TO service_role;


--
-- Name: TABLE estoque_reservas_kit; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.estoque_reservas_kit TO service_role;


--
-- Name: SEQUENCE estoque_reservas_kit_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.estoque_reservas_kit_id_seq TO service_role;
GRANT SELECT,USAGE ON SEQUENCE public.estoque_reservas_kit_id_seq TO authenticated;


--
-- Name: TABLE exercise_catalog; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.exercise_catalog TO anon;
GRANT ALL ON TABLE public.exercise_catalog TO authenticated;
GRANT ALL ON TABLE public.exercise_catalog TO service_role;


--
-- Name: TABLE exercise_substitutions; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.exercise_substitutions TO anon;
GRANT ALL ON TABLE public.exercise_substitutions TO authenticated;
GRANT ALL ON TABLE public.exercise_substitutions TO service_role;


--
-- Name: SEQUENCE exercise_substitutions_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.exercise_substitutions_id_seq TO anon;
GRANT ALL ON SEQUENCE public.exercise_substitutions_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.exercise_substitutions_id_seq TO service_role;


--
-- Name: TABLE financeiro_categorias; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.financeiro_categorias TO authenticated;
GRANT ALL ON TABLE public.financeiro_categorias TO service_role;


--
-- Name: TABLE financeiro_centros_custo; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.financeiro_centros_custo TO authenticated;
GRANT ALL ON TABLE public.financeiro_centros_custo TO service_role;


--
-- Name: TABLE financeiro_fornecedores; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.financeiro_fornecedores TO authenticated;
GRANT ALL ON TABLE public.financeiro_fornecedores TO service_role;


--
-- Name: TABLE financeiro_lancamentos; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.financeiro_lancamentos TO authenticated;
GRANT ALL ON TABLE public.financeiro_lancamentos TO service_role;


--
-- Name: TABLE financeiro_parcelas; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.financeiro_parcelas TO authenticated;
GRANT ALL ON TABLE public.financeiro_parcelas TO service_role;


--
-- Name: TABLE pedidos; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.pedidos TO anon;
GRANT ALL ON TABLE public.pedidos TO authenticated;
GRANT ALL ON TABLE public.pedidos TO service_role;


--
-- Name: TABLE financeiro_receitas; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.financeiro_receitas TO authenticated;
GRANT ALL ON TABLE public.financeiro_receitas TO service_role;


--
-- Name: TABLE fiscal_configuracoes; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fiscal_configuracoes TO service_role;
GRANT SELECT ON TABLE public.fiscal_configuracoes TO authenticated;


--
-- Name: TABLE fiscal_eventos; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fiscal_eventos TO service_role;
GRANT SELECT ON TABLE public.fiscal_eventos TO authenticated;


--
-- Name: SEQUENCE fiscal_eventos_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.fiscal_eventos_id_seq TO anon;
GRANT ALL ON SEQUENCE public.fiscal_eventos_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.fiscal_eventos_id_seq TO service_role;


--
-- Name: TABLE fiscal_webhook_eventos; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fiscal_webhook_eventos TO service_role;
GRANT SELECT ON TABLE public.fiscal_webhook_eventos TO authenticated;


--
-- Name: TABLE historico_refeicoes; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.historico_refeicoes TO anon;
GRANT ALL ON TABLE public.historico_refeicoes TO authenticated;
GRANT ALL ON TABLE public.historico_refeicoes TO service_role;


--
-- Name: TABLE insumos; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.insumos TO anon;
GRANT ALL ON TABLE public.insumos TO authenticated;
GRANT ALL ON TABLE public.insumos TO service_role;


--
-- Name: SEQUENCE insumos_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.insumos_id_seq TO anon;
GRANT ALL ON SEQUENCE public.insumos_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.insumos_id_seq TO service_role;


--
-- Name: TABLE itens_pedido; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.itens_pedido TO anon;
GRANT ALL ON TABLE public.itens_pedido TO authenticated;
GRANT ALL ON TABLE public.itens_pedido TO service_role;


--
-- Name: SEQUENCE itens_pedido_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.itens_pedido_id_seq TO anon;
GRANT ALL ON SEQUENCE public.itens_pedido_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.itens_pedido_id_seq TO service_role;


--
-- Name: TABLE loja_acessos; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.loja_acessos TO service_role;


--
-- Name: SEQUENCE loja_acessos_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.loja_acessos_id_seq TO service_role;
GRANT SELECT,USAGE ON SEQUENCE public.loja_acessos_id_seq TO authenticated;


--
-- Name: TABLE loja_eventos; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.loja_eventos TO service_role;
GRANT SELECT ON TABLE public.loja_eventos TO authenticated;


--
-- Name: SEQUENCE loja_eventos_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.loja_eventos_id_seq TO service_role;


--
-- Name: TABLE marketing_ai_budget_alerts; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_ai_budget_alerts TO service_role;
GRANT SELECT ON TABLE public.marketing_ai_budget_alerts TO authenticated;


--
-- Name: TABLE marketing_ai_budget_settings; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_ai_budget_settings TO service_role;
GRANT SELECT ON TABLE public.marketing_ai_budget_settings TO authenticated;


--
-- Name: TABLE marketing_ai_usage_allocations; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_ai_usage_allocations TO service_role;
GRANT SELECT ON TABLE public.marketing_ai_usage_allocations TO authenticated;


--
-- Name: TABLE marketing_assets; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_assets TO authenticated;
GRANT ALL ON TABLE public.marketing_assets TO service_role;


--
-- Name: TABLE marketing_audit_logs; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_audit_logs TO authenticated;
GRANT ALL ON TABLE public.marketing_audit_logs TO service_role;


--
-- Name: SEQUENCE marketing_audit_logs_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.marketing_audit_logs_id_seq TO anon;
GRANT ALL ON SEQUENCE public.marketing_audit_logs_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.marketing_audit_logs_id_seq TO service_role;


--
-- Name: TABLE marketing_brand_assets; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_brand_assets TO service_role;
GRANT SELECT ON TABLE public.marketing_brand_assets TO authenticated;


--
-- Name: TABLE marketing_brand_profiles; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_brand_profiles TO service_role;
GRANT SELECT ON TABLE public.marketing_brand_profiles TO authenticated;


--
-- Name: TABLE marketing_campaigns; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_campaigns TO authenticated;
GRANT ALL ON TABLE public.marketing_campaigns TO service_role;


--
-- Name: TABLE marketing_comments; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_comments TO authenticated;
GRANT ALL ON TABLE public.marketing_comments TO service_role;


--
-- Name: TABLE marketing_content_cards; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_content_cards TO service_role;
GRANT SELECT ON TABLE public.marketing_content_cards TO authenticated;


--
-- Name: TABLE marketing_content_radar; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_content_radar TO anon;
GRANT ALL ON TABLE public.marketing_content_radar TO authenticated;
GRANT ALL ON TABLE public.marketing_content_radar TO service_role;


--
-- Name: TABLE marketing_content_versions; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_content_versions TO service_role;
GRANT SELECT ON TABLE public.marketing_content_versions TO authenticated;


--
-- Name: TABLE marketing_edit_history; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_edit_history TO authenticated;
GRANT ALL ON TABLE public.marketing_edit_history TO service_role;


--
-- Name: SEQUENCE marketing_edit_history_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.marketing_edit_history_id_seq TO anon;
GRANT ALL ON SEQUENCE public.marketing_edit_history_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.marketing_edit_history_id_seq TO service_role;


--
-- Name: TABLE marketing_engagement_suggestions; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_engagement_suggestions TO anon;
GRANT ALL ON TABLE public.marketing_engagement_suggestions TO authenticated;
GRANT ALL ON TABLE public.marketing_engagement_suggestions TO service_role;


--
-- Name: TABLE marketing_generation_batches; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_generation_batches TO service_role;
GRANT SELECT ON TABLE public.marketing_generation_batches TO authenticated;


--
-- Name: TABLE marketing_generation_jobs; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_generation_jobs TO service_role;
GRANT SELECT ON TABLE public.marketing_generation_jobs TO authenticated;


--
-- Name: TABLE marketing_instagram_accounts; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_instagram_accounts TO authenticated;
GRANT ALL ON TABLE public.marketing_instagram_accounts TO service_role;


--
-- Name: TABLE marketing_instagram_credentials; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_instagram_credentials TO service_role;


--
-- Name: TABLE marketing_instagram_posts; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_instagram_posts TO authenticated;
GRANT ALL ON TABLE public.marketing_instagram_posts TO service_role;


--
-- Name: TABLE marketing_metrics; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_metrics TO authenticated;
GRANT ALL ON TABLE public.marketing_metrics TO service_role;


--
-- Name: SEQUENCE marketing_metrics_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.marketing_metrics_id_seq TO anon;
GRANT ALL ON SEQUENCE public.marketing_metrics_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.marketing_metrics_id_seq TO service_role;


--
-- Name: TABLE marketing_oauth_states; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_oauth_states TO service_role;


--
-- Name: TABLE marketing_product_assets; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_product_assets TO anon;
GRANT ALL ON TABLE public.marketing_product_assets TO authenticated;
GRANT ALL ON TABLE public.marketing_product_assets TO service_role;


--
-- Name: TABLE marketing_publish_attempts; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_publish_attempts TO anon;
GRANT ALL ON TABLE public.marketing_publish_attempts TO authenticated;
GRANT ALL ON TABLE public.marketing_publish_attempts TO service_role;


--
-- Name: TABLE marketing_radar_runs; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_radar_runs TO anon;
GRANT ALL ON TABLE public.marketing_radar_runs TO authenticated;
GRANT ALL ON TABLE public.marketing_radar_runs TO service_role;


--
-- Name: TABLE marketing_suggested_replies; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_suggested_replies TO authenticated;
GRANT ALL ON TABLE public.marketing_suggested_replies TO service_role;


--
-- Name: TABLE marketing_sync_runs; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_sync_runs TO anon;
GRANT ALL ON TABLE public.marketing_sync_runs TO authenticated;
GRANT ALL ON TABLE public.marketing_sync_runs TO service_role;


--
-- Name: TABLE marketing_user_roles; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.marketing_user_roles TO authenticated;
GRANT ALL ON TABLE public.marketing_user_roles TO service_role;


--
-- Name: TABLE meta_capi_entregas; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.meta_capi_entregas TO service_role;
GRANT SELECT ON TABLE public.meta_capi_entregas TO authenticated;


--
-- Name: SEQUENCE meta_capi_entregas_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.meta_capi_entregas_id_seq TO service_role;


--
-- Name: TABLE native_push_tokens; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.native_push_tokens TO anon;
GRANT ALL ON TABLE public.native_push_tokens TO authenticated;
GRANT ALL ON TABLE public.native_push_tokens TO service_role;


--
-- Name: TABLE notification_deliveries; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.notification_deliveries TO anon;
GRANT ALL ON TABLE public.notification_deliveries TO authenticated;
GRANT ALL ON TABLE public.notification_deliveries TO service_role;


--
-- Name: SEQUENCE notification_deliveries_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.notification_deliveries_id_seq TO anon;
GRANT ALL ON SEQUENCE public.notification_deliveries_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.notification_deliveries_id_seq TO service_role;


--
-- Name: TABLE notification_inbox; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.notification_inbox TO anon;
GRANT ALL ON TABLE public.notification_inbox TO authenticated;
GRANT ALL ON TABLE public.notification_inbox TO service_role;


--
-- Name: TABLE notification_schedules; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.notification_schedules TO anon;
GRANT ALL ON TABLE public.notification_schedules TO authenticated;
GRANT ALL ON TABLE public.notification_schedules TO service_role;


--
-- Name: SEQUENCE pedidos_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.pedidos_id_seq TO anon;
GRANT ALL ON SEQUENCE public.pedidos_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.pedidos_id_seq TO service_role;


--
-- Name: TABLE perfis; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.perfis TO anon;
GRANT ALL ON TABLE public.perfis TO authenticated;
GRANT ALL ON TABLE public.perfis TO service_role;


--
-- Name: TABLE perfis_clientes; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.perfis_clientes TO anon;
GRANT ALL ON TABLE public.perfis_clientes TO authenticated;
GRANT ALL ON TABLE public.perfis_clientes TO service_role;


--
-- Name: TABLE plano_nutri_ai_usage; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.plano_nutri_ai_usage TO service_role;


--
-- Name: TABLE planos_gerados; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.planos_gerados TO anon;
GRANT ALL ON TABLE public.planos_gerados TO authenticated;
GRANT ALL ON TABLE public.planos_gerados TO service_role;


--
-- Name: TABLE planos_marmitas; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.planos_marmitas TO service_role;
GRANT SELECT ON TABLE public.planos_marmitas TO authenticated;


--
-- Name: TABLE planos_marmitas_historico; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.planos_marmitas_historico TO service_role;
GRANT SELECT ON TABLE public.planos_marmitas_historico TO authenticated;


--
-- Name: SEQUENCE planos_marmitas_historico_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.planos_marmitas_historico_id_seq TO anon;
GRANT ALL ON SEQUENCE public.planos_marmitas_historico_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.planos_marmitas_historico_id_seq TO service_role;


--
-- Name: TABLE planos_marmitas_resumo; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.planos_marmitas_resumo TO anon;
GRANT ALL ON TABLE public.planos_marmitas_resumo TO authenticated;
GRANT ALL ON TABLE public.planos_marmitas_resumo TO service_role;


--
-- Name: TABLE planos_requisicoes; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.planos_requisicoes TO anon;
GRANT ALL ON TABLE public.planos_requisicoes TO authenticated;
GRANT ALL ON TABLE public.planos_requisicoes TO service_role;


--
-- Name: TABLE premium_audit; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.premium_audit TO service_role;


--
-- Name: TABLE premium_checkouts; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.premium_checkouts TO service_role;
GRANT SELECT ON TABLE public.premium_checkouts TO authenticated;


--
-- Name: TABLE premium_email_outbox; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.premium_email_outbox TO service_role;


--
-- Name: TABLE premium_email_templates; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.premium_email_templates TO service_role;


--
-- Name: TABLE premium_grants; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.premium_grants TO service_role;
GRANT SELECT ON TABLE public.premium_grants TO authenticated;


--
-- Name: TABLE premium_import_batches; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.premium_import_batches TO service_role;


--
-- Name: TABLE premium_import_rows; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.premium_import_rows TO service_role;


--
-- Name: TABLE premium_partners; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.premium_partners TO service_role;


--
-- Name: TABLE premium_payment_events; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.premium_payment_events TO service_role;


--
-- Name: TABLE premium_pending_benefits; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.premium_pending_benefits TO service_role;


--
-- Name: TABLE premium_plans; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.premium_plans TO service_role;


--
-- Name: TABLE premium_resource_periods; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.premium_resource_periods TO service_role;
GRANT SELECT ON TABLE public.premium_resource_periods TO authenticated;


--
-- Name: TABLE premium_settings; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.premium_settings TO service_role;


--
-- Name: TABLE premium_usage_events; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.premium_usage_events TO service_role;


--
-- Name: SEQUENCE premium_usage_events_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.premium_usage_events_id_seq TO anon;
GRANT ALL ON SEQUENCE public.premium_usage_events_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.premium_usage_events_id_seq TO service_role;


--
-- Name: TABLE produtos; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.produtos TO anon;
GRANT ALL ON TABLE public.produtos TO authenticated;
GRANT ALL ON TABLE public.produtos TO service_role;


--
-- Name: SEQUENCE produtos_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.produtos_id_seq TO anon;
GRANT ALL ON SEQUENCE public.produtos_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.produtos_id_seq TO service_role;


--
-- Name: TABLE produtos_imagens_backup; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.produtos_imagens_backup TO service_role;


--
-- Name: SEQUENCE produtos_imagens_backup_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.produtos_imagens_backup_id_seq TO anon;
GRANT ALL ON SEQUENCE public.produtos_imagens_backup_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.produtos_imagens_backup_id_seq TO service_role;


--
-- Name: TABLE produtos_imagens_variantes; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.produtos_imagens_variantes TO service_role;


--
-- Name: TABLE push_subscriptions; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.push_subscriptions TO anon;
GRANT ALL ON TABLE public.push_subscriptions TO authenticated;
GRANT ALL ON TABLE public.push_subscriptions TO service_role;


--
-- Name: TABLE receitas_externas; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.receitas_externas TO anon;
GRANT ALL ON TABLE public.receitas_externas TO authenticated;
GRANT ALL ON TABLE public.receitas_externas TO service_role;


--
-- Name: TABLE regioes_atendimento; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.regioes_atendimento TO anon;
GRANT ALL ON TABLE public.regioes_atendimento TO authenticated;
GRANT ALL ON TABLE public.regioes_atendimento TO service_role;


--
-- Name: TABLE tabela_taco; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.tabela_taco TO anon;
GRANT ALL ON TABLE public.tabela_taco TO authenticated;
GRANT ALL ON TABLE public.tabela_taco TO service_role;


--
-- Name: SEQUENCE tabela_taco_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.tabela_taco_id_seq TO anon;
GRANT ALL ON SEQUENCE public.tabela_taco_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.tabela_taco_id_seq TO service_role;


--
-- Name: TABLE trainer_plan_assignments; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.trainer_plan_assignments TO anon;
GRANT ALL ON TABLE public.trainer_plan_assignments TO authenticated;
GRANT ALL ON TABLE public.trainer_plan_assignments TO service_role;


--
-- Name: TABLE trainer_plan_days; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.trainer_plan_days TO anon;
GRANT ALL ON TABLE public.trainer_plan_days TO authenticated;
GRANT ALL ON TABLE public.trainer_plan_days TO service_role;


--
-- Name: TABLE trainer_plan_exercises; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.trainer_plan_exercises TO anon;
GRANT ALL ON TABLE public.trainer_plan_exercises TO authenticated;
GRANT ALL ON TABLE public.trainer_plan_exercises TO service_role;


--
-- Name: TABLE trainer_plan_templates; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.trainer_plan_templates TO anon;
GRANT ALL ON TABLE public.trainer_plan_templates TO authenticated;
GRANT ALL ON TABLE public.trainer_plan_templates TO service_role;


--
-- Name: TABLE training_day_exercises; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.training_day_exercises TO anon;
GRANT ALL ON TABLE public.training_day_exercises TO authenticated;
GRANT ALL ON TABLE public.training_day_exercises TO service_role;


--
-- Name: TABLE training_days; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.training_days TO anon;
GRANT ALL ON TABLE public.training_days TO authenticated;
GRANT ALL ON TABLE public.training_days TO service_role;


--
-- Name: TABLE training_plan_progress; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.training_plan_progress TO anon;
GRANT ALL ON TABLE public.training_plan_progress TO authenticated;
GRANT ALL ON TABLE public.training_plan_progress TO service_role;


--
-- Name: TABLE training_plans; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.training_plans TO anon;
GRANT ALL ON TABLE public.training_plans TO authenticated;
GRANT ALL ON TABLE public.training_plans TO service_role;


--
-- Name: TABLE training_profiles; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.training_profiles TO anon;
GRANT ALL ON TABLE public.training_profiles TO authenticated;
GRANT ALL ON TABLE public.training_profiles TO service_role;


--
-- Name: TABLE training_session_exercises; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.training_session_exercises TO anon;
GRANT ALL ON TABLE public.training_session_exercises TO authenticated;
GRANT ALL ON TABLE public.training_session_exercises TO service_role;


--
-- Name: TABLE training_sessions; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.training_sessions TO anon;
GRANT ALL ON TABLE public.training_sessions TO authenticated;
GRANT ALL ON TABLE public.training_sessions TO service_role;


--
-- Name: TABLE user_profiles; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.user_profiles TO anon;
GRANT ALL ON TABLE public.user_profiles TO authenticated;
GRANT ALL ON TABLE public.user_profiles TO service_role;


--
-- Name: TABLE vw_funil_loja_diario; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.vw_funil_loja_diario TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: supabase_admin
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: supabase_admin
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: supabase_admin
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- PostgreSQL database dump complete
--
