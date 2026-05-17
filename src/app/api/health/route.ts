import { NextResponse } from "next/server";

// Lightweight liveness probe used by Docker HEALTHCHECK and load-balancer
// readiness checks.  Intentionally skips DB/external-service checks — those
// belong in a separate /api/ready (readiness) endpoint if ever needed.
export function GET() {
  return NextResponse.json({ status: "ok" }, { status: 200 });
}
