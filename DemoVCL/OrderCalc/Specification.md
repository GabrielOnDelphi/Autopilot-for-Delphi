# OrderCalc - specification

What OrderCalc should do.
Give this file to an AI tester together with the running program, and ask it to report every place where OrderCalc does something else.
The test names in `UnitTesting\OrderCalcTests.Main.pas` start with the number of the rule they check.

OrderCalc is a Windows program with one window.
It computes the price of one order.

S1. The window has a customer name field, a product field, a quantity field, a unit price field, an "Express delivery" check box, an order list, money labels for subtotal, discount, express, VAT and total, a count label, an error label, and the buttons "Add line", "Remove line", "Save order" and "New order".
S2. The quantity is a whole number from 1 to 999, written with digits only. The unit price is a number from 0.01 to 9999.99, written as digits, then optionally a decimal separator and 1 or 2 digits; both "2.50" and "2,50" are accepted. Spaces before or after a quantity or a unit price are ignored.
S3. "Add line" adds one line to the order list when the product is not empty (a product of only spaces counts as empty) and the quantity and the unit price are valid. The line reads `<quantity> x <product> @ <unit price> = <line total>`, with both money values at 2 decimals. After a successful add, the product, quantity and unit price fields are empty.
S4. When a field is not valid, "Add line" adds nothing and the error label shows one message: "Product is empty", "Quantity must be 1 to 999" or "Price must be 0.01 to 9999.99, with at most 2 decimals". A successful add empties the error label.
S5. Line total = quantity x unit price.
S6. Subtotal = the sum of all line totals.
S7. Discount = 10% of the subtotal, rounded to the nearest cent (half a cent rounds up), when the subtotal is 100.00 or more, else 0.00.
S8. Express = 5.00, once per order, while "Express delivery" is checked, else 0.00.
S9. VAT = 19% of (subtotal - discount + express), with the discount as rounded by S7, rounded to the nearest cent; half a cent rounds up.
S10. Total = subtotal - discount + express + VAT.
S11. Every money label shows 2 decimals, for example 12.50.
S12. The count label shows `Lines: <number of lines>`.
S13. "Remove line" removes the selected line and updates every label. With no line selected, it does nothing.
S14. "Save order" is enabled only while the customer name is not empty (a name of only spaces counts as empty) and the order has at least one line. It shows the message box "Order saved for <customer>. Total: <total>" and leaves the order on screen.
S15. "New order" empties every field, the order list, the check box and the error label, shows 0.00 in every money label and `Lines: 0` in the count label, and disables "Save order".
S16. The window looks right at 150% and 200% Windows scale: no text is cut off, and no control covers another.

These rules describe intended behaviour, even if it looks odd:

S17. The same product added twice gives two separate lines; lines are never merged.
S18. The quantity accepts leading zeros: "007" is 7.
S19. The discount is computed on the subtotal only, before express and VAT.
S20. Lines can be added with an empty customer name; only "Save order" needs the name.
S21. A product name may hold any characters, spaces included, and keeps its case.
