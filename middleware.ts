import { NextRequest, NextResponse } from 'next/server';
import { paused, pausePage, unavailable } from './lib/maintenance';

export function middleware(request: NextRequest) {
  if (!paused()) return NextResponse.next();
  const path = request.nextUrl.pathname.replace(/\/+$/, '');
  if (path === '/api/mercadopago/webhook' || path === '/api/creditos/liberar' ||
      path.startsWith('/api/admin/') || path === '/admin' || path.startsWith('/admin/') ||
      path.startsWith('/_next/static/') || path === '/_next/image' || path === '/favicon.ico') {
    return NextResponse.next();
  }
  if (path.startsWith('/api/') || !['GET', 'HEAD'].includes(request.method)) return unavailable();
  return new NextResponse(pausePage, {
    headers: { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store',
      'Content-Security-Policy': "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'" },
  });
}
