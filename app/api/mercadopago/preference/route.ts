import { paused, unavailable } from '@/lib/maintenance';
import { NextRequest, NextResponse } from 'next/server';
import { createClient } from '@supabase/supabase-js';
import MercadoPagoConfig, { Preference } from 'mercadopago';
import { meioPagamentoEstaAtivo } from '../../../../lib/paymentConfig';
import { validarEstoquePedido } from '../../../../lib/orderStock';
import { criarSupabaseAdmin } from '../../../../lib/supabaseAdmin';
import { getCompanySettingsServer } from '@/lib/companySettingsServer';

interface ItemCheckout {
  id: number;
  nome: string;
  descricao?: string;
  imagem_url?: string;
  preco: number;
  quantidade: number;
  subtotal?: number;
}

export const runtime = 'nodejs';

const URL_PUBLICA_PADRAO = 'https://www.vivalevedf.com.br';

function normalizarSiteUrl(url: string) {
  const parsed = new URL(url);
  if (parsed.hostname === 'vivalevedf.com.br') {
    parsed.hostname = 'www.vivalevedf.com.br';
  }
  return parsed.toString().replace(/\/$/, '');
}

function urlPublicaHttpsValida(url?: string) {
  if (!url) return false;
  try {
    const parsed = new URL(url);
    const hostname = parsed.hostname.toLowerCase();
    const hostnamesInvalidos = ['localhost', '127.0.0.1', '0.0.0.0'];
    return parsed.protocol === 'https:' &&
      !hostnamesInvalidos.includes(hostname) &&
      !hostname.endsWith('.local') &&
      !hostname.startsWith('capacitor');
  } catch {
    return false;
  }
}

function resolverSiteUrlPublica(siteEmpresa?: string | null) {
  const candidatos = [
    process.env.MERCADOPAGO_SITE_URL,
    process.env.NEXT_PUBLIC_SITE_URL,
    process.env.NEXT_PUBLIC_APP_URL,
    siteEmpresa || '',
    process.env.VERCEL_PROJECT_PRODUCTION_URL ? `https://${process.env.VERCEL_PROJECT_PRODUCTION_URL}` : '',
    URL_PUBLICA_PADRAO,
  ];

  const url = candidatos.find(urlPublicaHttpsValida) || URL_PUBLICA_PADRAO;
  return normalizarSiteUrl(url);
}

function dividirNome(nome?: string) {
  const partes = String(nome ?? '').trim().split(/\s+/).filter(Boolean);
  if (partes.length <= 1) return { name: partes[0] || undefined, surname: undefined };
  return {
    name: partes.slice(0, -1).join(' '),
    surname: partes[partes.length - 1],
  };
}

function somenteDigitos(valor?: string) {
  return String(valor ?? '').replace(/\D/g, '');
}

function telefoneMercadoPago(telefone?: string) {
  const digitos = somenteDigitos(telefone);
  if (!digitos) return undefined;
  const semPais = digitos.startsWith('55') ? digitos.slice(2) : digitos;
  return {
    area_code: semPais.slice(0, 2),
    number: semPais.slice(2),
  };
}

function montarItensMercadoPago(itens: ItemCheckout[], pedido: any, nomeEmpresa: string) {
  const subtotalItens = itens.reduce((total, item) => {
    const subtotal = Number(item.subtotal ?? Number(item.preco || 0) * Number(item.quantidade || 0));
    return total + subtotal;
  }, 0);
  const valorFrete = Number(pedido.valor_frete || 0);
  const totalPedido = Number(pedido.valor_total || 0);
  const totalProdutosCobrado = Math.max(totalPedido - valorFrete, 0);

  if (Number(pedido.credito_valor_aplicado || 0) > 0) {
    return [{
      id: String(pedido.id),
      title: `Saldo do pedido ${nomeEmpresa} #${String(pedido.id).slice(0, 8).toUpperCase()}`,
      description: itens.map(item => `${item.quantidade}x ${item.nome}`).join(', ').slice(0, 250),
      quantity: 1,
      currency_id: 'BRL',
      unit_price: Number(totalPedido.toFixed(2)),
      category_id: 'food',
    }];
  }

  if (subtotalItens <= 0 || totalPedido <= 0) {
    return [{
      id: String(pedido.id),
      title: `Pedido ${nomeEmpresa} #${String(pedido.id).slice(0, 8).toUpperCase()}`,
      description: itens.map(item => `${item.quantidade}x ${item.nome}`).join(', ').slice(0, 250),
      quantity: 1,
      currency_id: 'BRL',
      unit_price: Number(totalPedido.toFixed(2)),
      category_id: 'food',
    }];
  }

  const alvoProdutosCentavos = Math.round(totalProdutosCobrado * 100);
  let centavosDistribuidos = 0;
  const itensPreferencia = itens.map((item, index) => {
    const subtotal = Number(item.subtotal ?? Number(item.preco || 0) * Number(item.quantidade || 0));
    const centavosLinha = index === itens.length - 1
      ? Math.max(alvoProdutosCentavos - centavosDistribuidos, 0)
      : Math.max(Math.round((subtotal / subtotalItens) * alvoProdutosCentavos), 0);
    centavosDistribuidos += centavosLinha;

    return {
      id: `produto_${item.id}`,
      title: `${item.quantidade}x ${item.nome}`.slice(0, 120),
      description: String(item.descricao || item.nome || `Produto ${nomeEmpresa}`).slice(0, 250),
      picture_url: item.imagem_url || undefined,
      quantity: 1,
      currency_id: 'BRL',
      unit_price: Number((centavosLinha / 100).toFixed(2)),
      category_id: 'food',
    };
  }).filter(item => item.unit_price > 0);

  if (valorFrete > 0) {
    itensPreferencia.push({
      id: `frete_${pedido.id}`,
      title: `Taxa de entrega ${nomeEmpresa}`,
      description: String(pedido.endereco_entrega || `Entrega ${nomeEmpresa}`).slice(0, 250),
      picture_url: undefined,
      quantity: 1,
      currency_id: 'BRL',
      unit_price: Number(valorFrete.toFixed(2)),
      category_id: 'shipping',
    });
  }

  return itensPreferencia;
}

function additionalInfoPedido(itens: ItemCheckout[], pedido: any, payer: any, nomeEmpresa: string) {
  const resumoItens = itens
    .map(item => `${item.quantidade}x ${item.nome} (${Number(item.preco || 0).toFixed(2)})`)
    .join('; ');

  return [
    `Pedido ${nomeEmpresa} #${pedido.id}`,
    `Itens: ${resumoItens}`,
    `Subtotal: ${Number(pedido.subtotal_produtos || 0).toFixed(2)}`,
    `Desconto: ${Number(pedido.desconto_valor || 0).toFixed(2)}`,
    `Frete: ${Number(pedido.valor_frete || 0).toFixed(2)}`,
    `Credito: ${Number(pedido.credito_valor_aplicado || 0).toFixed(2)}`,
    `Entrega: ${payer?.endereco || pedido.endereco_entrega || ''}`,
  ].join(' | ').slice(0, 600);
}

function enderecoMercadoPago(endereco?: string) {
  const partes = String(endereco ?? '').split(',').map(parte => parte.trim()).filter(Boolean);
  if (partes.length === 0) return undefined;

  return {
    street_name: partes[0],
    street_number: partes[1],
    city_name: partes[3],
    state_name: 'DF/GO',
    country_name: 'Brasil',
  };
}

export async function POST(request: NextRequest) {
  if (paused()) return unavailable();
  try {
    const accessToken = process.env.MERCADOPAGO_ACCESS_TOKEN;
    const company = await getCompanySettingsServer();
    const siteUrl = resolverSiteUrlPublica(company.site);
    const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL;
    const supabaseAnonKey = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY;
    const authorization = request.headers.get('authorization');

    if (!accessToken || accessToken.includes('seu_access_token')) {
      return NextResponse.json({ error: 'MERCADOPAGO_ACCESS_TOKEN não configurado.' }, { status: 500 });
    }
    if (!supabaseUrl || !supabaseAnonKey) {
      return NextResponse.json({ error: 'Supabase não configurado no servidor.' }, { status: 500 });
    }
    if (!authorization) {
      return NextResponse.json({ error: 'Usuário não autenticado.' }, { status: 401 });
    }

    const { pedidoId, itens, payer } = await request.json() as {
      pedidoId?: string;
      itens?: ItemCheckout[];
      payer?: { nome?: string; email?: string; telefone?: string; cpf?: string; endereco?: string; regiao?: string };
    };

    if (!pedidoId || !Array.isArray(itens) || itens.length === 0) {
      return NextResponse.json({ error: 'Pedido ou itens inválidos.' }, { status: 400 });
    }

    const supabase = createClient(supabaseUrl, supabaseAnonKey, {
      global: { headers: { Authorization: authorization } },
      auth: { persistSession: false },
    });

    if (!(await meioPagamentoEstaAtivo(supabase, 'mercado_pago'))) {
      return NextResponse.json({ error: 'O pagamento pelo Mercado Pago esta temporariamente desativado.' }, { status: 403 });
    }

    const { data: auth, error: authError } = await supabase.auth.getUser();
    if (authError || !auth.user) return NextResponse.json({ error: 'Faça login para pagar.' }, { status: 401 });
    const { data: pedido, error: pedidoError } = await supabase
      .from('pedidos')
      .select('id, valor_total, status, subtotal_produtos, valor_frete, desconto_valor, endereco_entrega, credito_valor_aplicado, itens')
      .eq('id', pedidoId)
      .eq('cliente_id', auth.user.id)
      .maybeSingle();

    if (pedidoError) throw pedidoError;
    if (!pedido) {
      return NextResponse.json({ error: 'Pedido não encontrado para este usuário.' }, { status: 404 });
    }

    await validarEstoquePedido(supabase, pedido.itens, pedido.id, 'mercado_pago');

    const client = new MercadoPagoConfig({ accessToken });
    const preference = new Preference(client);
    const baseUrl = normalizarSiteUrl(siteUrl);
    const backUrls = {
      success: `${baseUrl}/pagamento/sucesso`,
      pending: `${baseUrl}/pagamento/pendente`,
      failure: `${baseUrl}/pagamento/falha`,
    };
    const nomePagador = dividirNome(payer?.nome);
    const cpfPagador = somenteDigitos(payer?.cpf);
    const telefonePagador = telefoneMercadoPago(payer?.telefone);
    const enderecoPagador = enderecoMercadoPago(payer?.endereco || pedido.endereco_entrega);
    const itensPreferencia = montarItensMercadoPago(pedido.itens, pedido, company.nome_fantasia);
    const inicioVigencia = new Date();
    const fimVigencia = new Date(inicioVigencia.getTime() + 3 * 24 * 60 * 60 * 1000);

    const body = {
      external_reference: pedidoId,
      expires: true,
      expiration_date_from: inicioVigencia.toISOString(),
      expiration_date_to: fimVigencia.toISOString(),
      notification_url: `${baseUrl}/api/mercadopago/webhook`,
      auto_return: 'all',
      back_urls: backUrls,
      additional_info: additionalInfoPedido(pedido.itens, pedido, payer, company.nome_fantasia),
      payer: {
        name: nomePagador.name,
        surname: nomePagador.surname,
        email: payer?.email,
        phone: telefonePagador,
        identification: cpfPagador.length === 11 ? {
          type: 'CPF',
          number: cpfPagador,
        } : undefined,
        address: enderecoPagador ? {
          street_name: enderecoPagador.street_name,
          street_number: enderecoPagador.street_number,
        } : undefined,
      },
      payment_methods: {
        excluded_payment_types: [],
      },
      items: itensPreferencia,
      shipments: enderecoPagador ? {
        mode: 'not_specified',
        cost: 0,
        free_shipping: Number(pedido.valor_frete || 0) === 0,
        receiver_address: enderecoPagador,
      } : undefined,
      statement_descriptor: company.nome_fantasia.normalize('NFD').replace(/[^A-Za-z0-9 ]/g, '').toUpperCase().slice(0, 22),
      metadata: {
        pedido_id: pedidoId,
        cliente_regiao: payer?.regiao,
      },
    };

    const resposta = await preference.create({ body });

    if (resposta.id) {
      const { error } = await criarSupabaseAdmin()
        .from('pedidos')
        .update({
          mercado_pago_preference_id: String(resposta.id),
          meio_pagamento: 'mercado_pago',
          updated_at: new Date().toISOString(),
        })
        .eq('id', pedidoId);
      if (error) throw error;
    }

    return NextResponse.json({
      preferenceId: resposta.id,
      initPoint: resposta.init_point,
      sandboxInitPoint: resposta.sandbox_init_point,
    });
  } catch (error: any) {
    return NextResponse.json({ error: error.message || 'Erro ao criar preferência Mercado Pago.' }, { status: 500 });
  }
}
