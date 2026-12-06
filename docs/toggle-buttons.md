# Toggle buttons

Formatting controls can display three values. Off means the selection has none of the formatting, on means it all has the formatting, and mixed means the selection contains both. The app derives that value from its document and selection. Dagda displays it and exposes it for inspection. A button with no toggle declaration keeps its existing appearance and behavior.

A Bold button should display mixed when only part of the selection is bold. A change of selection refreshes the displayed and inspected value without sending an activation. Pointer, keyboard, and driver activation each reach the app's existing command exactly once. The app decides the state to publish after activation. A driver can read it without moving the writer's selection.
