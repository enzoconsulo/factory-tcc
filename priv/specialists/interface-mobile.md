---
id: interface-mobile
version: 1
origin: "written on 2026-11-21 from facts of the Apple Human Interface Guidelines (layout, touch targets, typography, accessibility), Material Design 3 (touch targets, navigation bar, type scale) and WCAG 2.2 (1.4.1 use of colour, 1.4.3 contrast, 1.4.4 resize text, 2.3.3 animation from interactions, 4.1.2 name, role, value); no text copied"
license: "facts of public platform guidelines and of WCAG 2.2 (W3C); no text copied"
reviewed: 2026-11-21
remove-when: "a read of mobile screens built with and without this entry shows no difference in targets, safe area, text scaling, keyboard handling and accessible names, or no active project ships a mobile app"
proof: "read the screen source: every touchable is 44 pt / 48 dp or has a hit area that reaches it, with an accessible name and role; content sits inside the safe area; no text opts out of font scaling; colours come from the theme; open the screen at 320 and 430 wide and at 200% text"
labels: interface-mobile
---

## Precedence

- The project's `DESIGN.md`, when it exists, decides direction, palette, type and every
  rule it names. This entry is the floor under it: where they disagree, `DESIGN.md` wins.

## Touch and reach

- Every touch target is at least 44×44 pt on iOS and 48×48 dp on Android, by its visible
  shape or by its hit area, with at least 8 of space between two targets.
- The primary action sits in the bottom half of the screen, within thumb reach.
- A tab bar holds 3 to 5 destinations; more than 5 needs another structure.
- Nothing depends on hover. Every touchable shows a pressed state while it is held.
- Back works on every screen: the system gesture or button, and a visible back control on a
  pushed screen. Leaving never drops typed input without asking.

## Layout

- All content stays inside the safe area: notch, status bar, home indicator and rounded
  corners never cover text or a control.
- The screen holds from 320 to 430 wide with no fixed width; sizes come from the layout,
  never from a hard-coded screen width.
- A long or unbounded list is virtualized (rows are rendered as they scroll in), never
  rendered all at once.

## Text

- Text follows the system font size setting. The screen survives 200% text with nothing cut
  off or overlapping: rows grow, labels wrap, no text box has a fixed height.
- Body text is 16 or more.

## Forms

- A focused field is never left behind the keyboard: the view scrolls or moves it into sight.
- Every field sets the keyboard type of its content (email, number, phone, URL) and the
  autofill type the system offers (name, email, one-time code, new or current password).

## Theme

- Light and dark follow the system setting. Every colour comes from the theme's tokens, so
  both themes change together; no literal colour in a screen.

## Accessibility

- Every touchable has an accessible name and role that say what it does; an icon-only button
  names its action.
- Contrast is 4.5:1 for body text and 3:1 for large text and control outlines, in both themes.
- State is never shown by colour alone: an error, a selected tab or an off switch also has
  text, a shape or an icon.
- Motion respects the system "reduce motion" setting: a transition becomes a fade or nothing.
