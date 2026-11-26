# LAME 3.100 (libmp3lame)

The upstream `LICENSE` file states:

> Can I use LAME in my commercial program?
>
> Yes, you can, under the restrictions of the LGPL (see COPYING
> in this folder). The easiest way to do this is to:
>
> 1. Link to LAME as separate library (libmp3lame.a on unix or
>    lame_enc.dll or libmp3lame.dll on windows)
>
> 2. Fully acknowledge that you are using LAME, and give a link
>    to our web site, www.mp3dev.org
>
> 3. If you make modifications to LAME, you *must* release these
>    modifications back to the LAME project, under the LGPL.

LAME 3.100's `COPYING` contains the GNU Library General Public License,
version 2 (June 1991). The complete unmodified `LICENSE` and `COPYING` files
are in the `lame-3.100.tar.gz` archive shipped in `corresponding-source/`.
The LAME encoder is dynamically linked as a replaceable library by the
reviewed FFmpeg build; the optional LAME command-line frontend is not shipped.
Source: https://lame.sourceforge.io/ and the SHA-256-verified archive in
`scripts/fetch-corresponding-source.sh`.
