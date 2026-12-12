// Runs before every page: a fresh CSP nonce per request (Next.js reads it from
// the request's Content-Security-Policy header and puts it on its scripts),
// and personal links (/v/<slug>?k=<token>) go to the route that swaps the
// token for a cookie.
//
// This is the Edge `middleware` convention, not Node-only `proxy`: the
// Cloudflare adapter runs Edge middleware, and Node middleware there is
// experimental.
import { NextResponse, type NextRequest } from "next/server";

const SLUG_PATH = /^\/v\/([A-Za-z0-9]{10})\/?$/;

export function contentSecurityPolicy(nonce: string, dev: boolean): string {
  return [
    "default-src 'self'",
    `script-src 'self' 'nonce-${nonce}' 'strict-dynamic'${dev ? " 'unsafe-eval'" : ""}`,
    // React style props and the player's layout set inline styles.
    "style-src 'self' 'unsafe-inline'",
    "img-src 'self' data: blob:",
    "media-src 'self' blob:",
    `connect-src 'self'${dev ? " ws: wss:" : ""}`,
    "worker-src 'self' blob:",
    "font-src 'self'",
    "object-src 'none'",
    "base-uri 'none'",
    "form-action 'self'",
    "frame-ancestors 'none'",
    ...(dev ? [] : ["upgrade-insecure-requests"]),
  ].join("; ");
}

export function middleware(request: NextRequest): NextResponse {
  const { pathname, searchParams } = request.nextUrl;
  const invite = SLUG_PATH.exec(pathname);
  if (invite && searchParams.has("k")) {
    const url = request.nextUrl.clone();
    url.pathname = `/v/${invite[1]}/enter`;
    return NextResponse.rewrite(url);
  }

  const bytes = new Uint8Array(16);
  crypto.getRandomValues(bytes);
  const nonce = btoa(String.fromCharCode(...bytes));
  const csp = contentSecurityPolicy(nonce, process.env.NODE_ENV === "development");
  const requestHeaders = new Headers(request.headers);
  requestHeaders.set("x-nonce", nonce);
  requestHeaders.set("Content-Security-Policy", csp);
  const response = NextResponse.next({ request: { headers: requestHeaders } });
  response.headers.set("Content-Security-Policy", csp);
  return response;
}

export const config = {
  matcher: [
    {
      source: "/((?!api/|m/|_next/static|_next/image|favicon.ico).*)",
      missing: [
        { type: "header", key: "next-router-prefetch" },
        { type: "header", key: "purpose", value: "prefetch" },
      ],
    },
  ],
};
