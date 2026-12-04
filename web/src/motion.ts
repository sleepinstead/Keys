import type { Transition } from 'motion/react';

// Short, critically damped tweens. Motion here only shows where something came
// from or went (dialogs, menus, tooltips, collapsing sections); nothing bounces.
export const ease: [number, number, number, number] = [0.2, 0, 0, 1];

export const quick: Transition = { duration: 0.15, ease };
export const smooth: Transition = { duration: 0.22, ease };
/** Height changes (collapsing sections). */
export const reveal: Transition = { duration: 0.24, ease };

/** Popovers, menus, tooltips: a small scale from their trigger. */
export const pop = {
  initial: { opacity: 0, scale: 0.97 },
  animate: { opacity: 1, scale: 1 },
  exit: { opacity: 0, scale: 0.98, transition: { duration: 0.1, ease } },
  transition: quick,
};

/** Dialog panels. */
export const dialog = {
  initial: { opacity: 0, scale: 0.97, y: 6 },
  animate: { opacity: 1, scale: 1, y: 0 },
  exit: { opacity: 0, scale: 0.98, y: 2, transition: { duration: 0.12, ease } },
  transition: smooth,
};

export const fade = {
  initial: { opacity: 0 },
  animate: { opacity: 1 },
  exit: { opacity: 0, transition: { duration: 0.1, ease } },
  transition: quick,
};

export const collapse = {
  initial: { height: 0, opacity: 0 },
  animate: { height: 'auto', opacity: 1 },
  exit: { height: 0, opacity: 0 },
  transition: reveal,
};

