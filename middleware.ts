import { NextRequest, NextResponse } from 'next/server';
import { paused, pausePage, unavailable } from './lib/maintenance';

export function middleware(request: NextRequest) {
  if (!paused()) return NextResponse.next();
  const path = request.nextUrl.pathname.replace(/\/+$/, '').toLowerCase() || '/';
  if (path.startsWith('/api/')) {
    if (path === '/api/mercadopago/webhook' || path === '/api/creditos/liberar') return NextResponse.next();
    if (/^\/api\/(cielo|mercadopago|creditos|premium\/checkout)(\/|$)/.test(path)) return unavailable();
    return NextResponse.next();
  }
  if (path !== '/' && !/^\/(loja|cardapio|produto|checkout|sacola|pagamento|google-merchant-feed\.xml)(\/|$)/.test(path)) {
    return NextResponse.next();
  }
  if (!['GET', 'HEAD'].includes(request.method)) return unavailable();
  return new NextResponse(pausePage, {
    headers: { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store',
      'Content-Security-Policy': "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'" },
  });
}
