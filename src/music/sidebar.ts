// Shows or hides the music library sidebar with the native slide: the
// sidebar's width and the content around it animate together.

import { LayoutAnimation } from "nsh";
import { musicSidebarOpen } from "../state/ui";
import { duration, motion } from "../ui";

export function setMusicSidebarOpen(open: boolean) {
  if (open === musicSidebarOpen()) return;
  const ms = duration(motion.sheet);
  if (ms > 0) {
    LayoutAnimation.configureNext(LayoutAnimation.create(ms, "easeInEaseOut", "opacity"));
  }
  musicSidebarOpen.set(open);
}
