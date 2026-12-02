/**
 * Tenant that the demo vehicles and the demo dashboard user belong to.
 *
 * The sample has one tenant. The GPS processor assigns it to a vehicle the first time
 * the vehicle reports, and the demo user is created with the same `custom:tenantId`, so
 * the tenant checks in the APIs pass for the demo and deny everyone else. A real
 * multi-tenant deployment needs a registration step that assigns each vehicle and user
 * to its own tenant; see the note at the top of README.md.
 */
export const DEMO_TENANT_ID = "demo-tenant";
