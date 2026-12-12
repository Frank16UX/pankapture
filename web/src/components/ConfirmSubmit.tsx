"use client";

import { useState } from "react";

/** A destructive submit button that asks once more inline. */
export function ConfirmSubmit({ label, confirmLabel, question }: { label: string; confirmLabel: string; question: string }) {
  const [asking, setAsking] = useState(false);
  if (!asking) {
    return (
      <button type="button" className="danger" onClick={() => setAsking(true)}>
        {label}
      </button>
    );
  }
  return (
    <span className="row" role="group" aria-label={question}>
      <span>{question}</span>
      <button type="submit" className="danger">
        {confirmLabel}
      </button>
      <button type="button" onClick={() => setAsking(false)}>
        Cancel
      </button>
    </span>
  );
}
