import type { Metadata } from "next";
import { redirect } from "next/navigation";
import { SignInForm } from "@/components/SignInForm";
import { currentOwner } from "@/lib/owner-page";

export const metadata: Metadata = { title: "Sign in" };

export default async function SignInPage() {
  const { owner } = await currentOwner();
  if (owner) redirect("/");
  return (
    <main className="page narrow stack" style={{ marginTop: "12vh" }}>
      <h1>Sign in</h1>
      <p className="muted">This site belongs to one person. Viewers don&rsquo;t need an account.</p>
      <SignInForm />
    </main>
  );
}
